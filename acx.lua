-- acx.lua: Project ACX's time-budget layer for Dereth's Tank (2026-11-30). Applied by patch_tank.py; see README.md.
--
-- Why. Pyreal stops a plugin entry (one event, or one resume of a task) that runs past 4 ms, and suspends the plugin
-- at three of those in a minute. The 4 ms include the host's answers. In the bindings every property of an object
-- handle (`it.name`, `it.wielder`, `it.class`) is one call into the host, and Tank's tick loops over the whole
-- inventory dozens of times, reading two or three properties of each item each time: with 300 and more items (a
-- salvage barrel) one tick is tens of thousands of host calls. And a plugin cannot time itself: `os.clock()` is the
-- frame's time, the same for a whole entry, so "pause after 2 ms" never fires.
--
-- What this does, for every Tank file at once (the patcher rewrites the calls, no per-site fixes):
--   1. A snapshot. `__acx.items()` stands for `game.inventory.items()`: the inventory is read once and each item's
--      properties are kept as they are first read, until Tank next waits for something (`task.sleep`, `pawait`), its
--      next tick, or a quarter second. Within that span the game cannot have changed in a way Tank has seen, so a
--      loop that reads again what an earlier loop read costs no host call. `__acx.find` does the same for
--      `game.world:find`.
--   2. Counted work. Each host call made through here, and each turn of a loop (`__acx.ipairs` stands for `ipairs`),
--      is counted. When a task has done LIMIT units since it last waited, it pauses to the next frame
--      (`task.sleep(0)`, a new entry with a new 4 ms) and carries on. Where the code may not pause (an event
--      handler, a sort's comparison) it runs straight through, as it always did.
--   3. Telemetry. `tank-acx-<Character>.txt` in Tank's data folder: per quarter minute, the ticks, the pauses, the most work
--      between two pauses and the host calls saved, so the limit can be set from what happened, not guessed.

local M = {}

-- Work units. One host call through this layer is HOST units; LIMIT units a slice. At 1 to 5 microseconds a host
-- call, LIMIT is 0.3 to 1.5 ms of host time: well inside an entry's 4 ms with room for what is not counted.
local HOST = 3
local RAW = 6        -- a loop turn holding a plain host object: its body's reads are not seen here
local ITER = 0.25    -- any other loop turn
local FIND = 20      -- a search of the world, and SNAP a read of the inventory, before what they find
local SNAP = 30
local BIG = 40      -- a read that brings a whole table from the host (the character's enchantments or skills, an
local EACH = 2      -- item's appraisal): the call, and each entry it brings
local LIMIT = 700
local TTL = 0.25     -- seconds of frame time a snapshot lives when nothing ends it sooner

local real_sleep = task.sleep
local real_pawait = pawait
local real_await = await

local NIL = {}       -- a property read as nil, kept
local gen = 1        -- raised to drop everything kept
local inv, inv_at = nil, -1
local frame = -1     -- the frame time last seen: a new one is a new entry
local work = 0

local heavy          -- counts such a read (below, with the pauses)
local S = { ticks = 0, pauses = 0, max = 0, stuck = 0, stuck_max = 0, reads = 0, kept = 0, calls = 0, snaps = 0, big = 0,
	finds = 0, items = 0 }
local lines, wrote_at = {}, -1

-- Handles ----------------------------------------------------------------------------------------------------------
-- A handle here has the shape of the bindings' own (`{ id = id }` and a metatable), so it copies to the host as one
-- and passes for one; what it kept and the host's handle are held beside it, not in it.
local kept = setmetatable({}, { __mode = "k" })    -- handle -> { [0] = gen, [key] = value }
local under = setmetatable({}, { __mode = "k" })   -- handle -> the bindings' handle
local counted = {}                                 -- a method of the bindings' -> the same, counted
local meta = {}

meta.__index = function(p, k)
	local c = kept[p]
	if c[0] ~= gen then
		table.clear(c)
		c[0] = gen
	end
	local v = c[k]
	if v ~= nil then
		S.kept = S.kept + 1
		if v == NIL then
			return nil
		end
		return v
	end
	v = under[p][k]
	if type(v) == "function" then
		-- a method (`it:int(5)`, `o:distance()`): the call is the host call, counted when it is made
		local w = counted[v]
		if w == nil then
			local f = v
			local whole = k == "appraisal" or k == "properties"
			w = function(...)
				if whole then
					heavy(40)
				else
					work = work + HOST
				end
				S.calls = S.calls + 1
				return f(...)
			end
			counted[v] = w
		end
		v = w
	else
		work = work + HOST
		S.reads = S.reads + 1
	end
	c[k] = v == nil and NIL or v
	return v
end
meta.__newindex = function()
	error("an object handle is read-only", 2)
end
meta.__tostring = function(p)
	return string.format("object 0x%08X", rawget(p, "id") or 0)
end

local function wrap(o)
	if o == nil or getmetatable(o) == meta then
		return o
	end
	local p = setmetatable({ id = rawget(o, "id") }, meta)
	kept[p] = { [0] = gen }
	under[p] = o
	return p
end
M.wrap = wrap

-- Pauses -----------------------------------------------------------------------------------------------------------

local function fresh()
	gen = gen + 1
	inv = nil
	work = 0
end

local function pause()
	if not coroutine.isyieldable() then
		-- a handler, or inside a sort: no pause is possible, and the count runs on
		S.stuck = S.stuck + 1
		if work > S.stuck_max then
			S.stuck_max = work
		end
		return
	end
	S.pauses = S.pauses + 1
	if work > S.max then
		S.max = work
	end
	work = 0
	real_sleep(0)
	work = 0
end

-- The frame's time: a new one means a new entry, whose work starts at nothing.
local function now()
	local t = os.clock()
	if t ~= frame then
		frame = t
		work = 0
	end
	return t
end

-- A read that brings a whole table of about `n` entries from the host. It is counted before it is made, and the
-- task pauses first when the count would pass the limit, so the read falls in a fresh entry.
heavy = function(n)
	local cost = BIG + EACH * (n or 0)
	if work > 0 and work + cost > LIMIT then
		pause()
	end
	work = work + cost
	S.big = S.big + 1
end

-- `game.player.enchantments` and `game.player.skills`: the bindings read each once an entry and keep it, so each is
-- counted once a frame, at the size it last had.
local ench_n, ench_frame, skills_n, skills_frame = 60, -1, 55, -1
function M.enchantments()
	if now() ~= ench_frame then
		heavy(ench_n)
		ench_frame = now()
	end
	local list = game.player.enchantments
	if type(list) == "table" then
		ench_n = #list
	end
	return list
end
function M.skills()
	if now() ~= skills_frame then
		heavy(skills_n)
		skills_frame = now()
	end
	local list = game.player.skills
	if type(list) == "table" then
		skills_n = #list
	end
	return list
end

-- `task.sleep`, `pawait` and `await`: what was kept is dropped before the wait (a handler running meanwhile reads
-- the game anew) and after it (so does the task).
function M.sleep(ms)
	fresh()
	real_sleep(ms)
	fresh()
end

function M.pawait(p)
	fresh()
	local r = table.pack(real_pawait(p))
	fresh()
	return table.unpack(r, 1, r.n)
end

function M.await(p)
	fresh()
	local r = table.pack(real_await(p))
	fresh()
	return table.unpack(r, 1, r.n)
end

-- A place a long stretch may pause at, where no loop runs.
function M.breathe()
	if work >= LIMIT then
		pause()
	end
end

-- Loops ------------------------------------------------------------------------------------------------------------

-- `for i, v in __acx.ipairs(t)`: as `ipairs(t)`, each turn counted, pausing at the limit.
function M.ipairs(t)
	if type(t) ~= "table" then
		error("bad argument #1 to 'ipairs' (table expected, got " .. type(t) .. ")", 2)
	end
	local i = 0
	return function()
		i = i + 1
		local v = t[i]
		if v == nil then
			return nil
		end
		if type(v) == "table" and getmetatable(v) ~= meta and getmetatable(v) ~= nil and rawget(v, "id") ~= nil then
			work = work + RAW
		else
			work = work + ITER
		end
		if work >= LIMIT then
			pause()
		end
		return i, v
	end
end

-- The inventory ----------------------------------------------------------------------------------------------------

-- `game.inventory.items()`, read once per span (see the top). The list is shared: callers read it, none changes it.
function M.items()
	local t = now()
	work = work + HOST
	if inv == nil or t - inv_at > TTL or t < inv_at then
		gen = gen + 1
		local raw = game.inventory.items()
		local list = {}
		for i = 1, #raw do
			list[i] = wrap(raw[i])
		end
		inv, inv_at = list, t
		work = work + SNAP + #raw * 0.5
		S.snaps = S.snaps + 1
		S.items = #raw
	end
	return inv
end

-- `game.world:find(filter, pred)`, its handles keeping what is read of them.
function M.find(filter, pred)
	now()
	local found = game.world:find(filter, pred)
	work = work + FIND + #found
	S.finds = S.finds + 1
	for i = 1, #found do
		found[i] = wrap(found[i])
	end
	return found
end

-- Tank's tick begins: nothing kept from the last one. Now and then, what happened is written down.
function M.tick()
	fresh()
	S.ticks = S.ticks + 1
	local t = now()
	if wrote_at < 0 or t < wrote_at then
		wrote_at = t
	elseif t - wrote_at >= 15 then
		M.report(t - wrote_at)
		wrote_at = t
	end
end

function M.report(span)
	local saved = S.kept
	local line = string.format(
		"%s %s: %.0f s, %d ticks, %d pauses (most work between two %.0f of %d), %d items, %d snapshots, %d finds, "
			.. "%d property reads + %d method calls + %d whole-table reads to the host, %d reads answered from the snapshot; could not pause %d times (most work then %.0f)",
		os.date("%H:%M:%S"), tostring(game.player.name), span or 0, S.ticks, S.pauses, S.max, LIMIT, S.items, S.snaps,
		S.finds, S.reads, S.calls, S.big, saved, S.stuck, S.stuck_max)
	table.insert(lines, line)
	while #lines > 60 do
		table.remove(lines, 1)
	end
	S.ticks, S.pauses, S.max, S.stuck, S.stuck_max, S.reads, S.kept, S.calls, S.snaps, S.finds, S.big = 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
	pcall(function()
		-- one file a character: two clients share the data folder, and each would write over the other's
		local who = string.gsub(tostring(game.player.name), "[^%w]", "")
		files.save_data("tank-acx-" .. who .. ".txt", table.concat(lines, "\n") .. "\n")
	end)
	return line
end

-- Weapons -----------------------------------------------------------------------------------------------------------
-- VTank's `auto` reads what a monster is weak to from a catalog it ships; Dereth's Tank has none, so `auto` could not
-- tell one weapon, or one element, from another. acxweak.lua is that catalog, made from the server's own data
-- (gen_weak.py): each creature's resistance and armor by damage type, and its creature type.
--
-- A weapon's score against a monster is the hit the server would deal with it, as far as the weapon decides it,
-- by the server's own rules (ACE.Server: DamageEvent, SpellProjectile, WorldObject_Weapon; ACX's bombs and loot
-- rolls in AcxBombWcids and LootGenerationFactory_AcxMutations):
--     resistance   the monster's own, times the largest of: a rend (an imbue, by the wielder's base skill), a
--                  resistance cleave (fixed, on the weapon), a vulnerability on the monster (a bomb leaves its own)
--     armor        what the monster's armor lets through, the armor first cut by Armor Rending (imbue, by skill),
--                  Armor Cleaving (fixed: the [AC] roll) or a Nether bomb's Imperil; spells are not stopped by armor
--     criticals    their chance (Biting Strike, [BS], fixed; Critical Strike, imbue, by skill) and how hard they hit
--                  (Crushing Blow, [CB], fixed; Crippling Blow, imbue, by skill)
--     slayer       its multiplier against the creature type it names
-- The fixed ones are read off the weapon; the imbues are worked out from the character's base skill each time, so the
-- choice moves as the character grows. Among weapons of one kind the score is times the weapon's average hit.
local okw, WEAK = pcall(require, "acxweak")
if not okw or type(WEAK) ~= "table" or WEAK.v ~= 2 then
	WEAK = { v = 2, slayer = {}, buff = {}, p = {}, c = {} }
end
-- acxweak.lua is the standard catalog: the game's own creatures and spells, as every server built on ACEmulator has
-- them. A server with creatures, spells or rules of its own adds a small catalog of what differs there
-- (gen_weak.py --world-name), named in acxservers.lua. The one whose name the world's name begins with is used, so
-- one build serves every server and the player sets nothing.
local SERVERS = {}
do
	local ok, names = pcall(require, "acxservers")
	for _, name in ipairs(ok and type(names) == "table" and names or {}) do
		local ok2, cat = pcall(require, name)
		if ok2 and type(cat) == "table" and cat.v == 2 and type(cat.world) == "string" and cat.world ~= "" then
			table.insert(SERVERS, cat)
		end
	end
end

-- Server rules: where servers differ in what a weapon does. A server's own catalog carries its rules; these are
-- stock ACEmulator's.
--   armor_cleave_as_is   an Armor Cleaving value under 1 is the share of armor left (Project ACX's loot roll, 0.625).
--                        Stock ACE reads no value: a cleaving weapon leaves 1 - (0.1 + 0.05 x its highest spell level)
--   ignore_all_armor     the share of armor an "ignore all armor" weapon leaves: 0 in stock ACE, 0.15 on Project ACX
--   loot_slayer          the multiplier of a slayer weapon whose kind the catalog does not list (a loot roll)
--   bombs                Project ACX's Alchemist bombs: { first =, last = } their weenie numbers, { skill = } their
--                        attack skill's number, { tier = } the data property that tells the loot tier; nil elsewhere
local STOCK = { armor_cleave_as_is = false, ignore_all_armor = 0, loot_slayer = 1.3 }
local KINDS = { "d", "e", "m" }

-- The server the character is on: `own`, its own catalog or nil; `rules`; `bombs`. Looked up every ten seconds
-- (a client can leave one world for another).
local here = { at = -100, world = false, own = nil, rules = STOCK, bombs = nil }
local forget = nil   -- set where weapons' facts are kept: they are read by the rules
local function server()
	local t = now()
	if t >= here.at and t - here.at < 10 then
		return here
	end
	here.at = t
	work = work + HOST
	local ok, info = pcall(function()
		return session.info()
	end)
	local world = ok and type(info) == "table" and type(info.world) == "string" and info.world or nil
	if world ~= here.world then
		here.world, here.own = world, nil
		local low = world ~= nil and string.lower(world) or nil
		for _, cat in ipairs(SERVERS) do
			local name = string.lower(cat.world)
			if low ~= nil and string.sub(low, 1, #name) == name then
				here.own = cat
			end
		end
		local r = {}
		local function take(from)
			if type(from) == "table" then
				for k, v in pairs(from) do
					r[k] = v
				end
			end
		end
		take(STOCK)
		take(WEAK.rules)
		take(here.own ~= nil and here.own.rules or nil)
		here.rules = r
		here.bombs = type(r.bombs) == "table" and r.bombs or nil
		if forget ~= nil then
			forget()
		end
	end
	return here
end
function M.rules()
	return server().rules
end
function M.world()
	local s = server()
	return s.world, s.own ~= nil and s.own.world or nil
end

-- What spell `id` adds to a weapon's hit, of kind `k`: d, damage (Blood Drinker, Blood Thirst); e, a caster's
-- elemental damage (Spirit Drinker, Spirit Thirst); m, a launcher's modifier. The server's own figure where it has one.
local function buff_of(k, id)
	local own = server().own
	local v = own ~= nil and type(own.buff) == "table" and type(own.buff[k]) == "table" and own.buff[k][id] or nil
	if v == nil then
		v = type(WEAK.buff) == "table" and type(WEAK.buff[k]) == "table" and WEAK.buff[k][id] or nil
	end
	return v ~= nil and v > 0 and v or nil
end
-- The multiplier of slayer weapon `wcid`, where a catalog lists it.
local function slayer_of(wcid)
	local own = server().own
	local v = own ~= nil and type(own.slayer) == "table" and own.slayer[wcid] or nil
	return v or (type(WEAK.slayer) == "table" and WEAK.slayer[wcid]) or nil
end
local BITS = { 0x1, 0x2, 0x4, 0x8, 0x10, 0x20, 0x40, 0x400 }          -- slash pierce blunt cold fire acid lightning nether
local REND = { 0x8, 0x10, 0x20, 0x80, 0x200, 0x40, 0x100, 0x4000 }     -- the rending imbue of each, in that order
local NAMES = { "slash", "pierce", "blunt", "cold", "fire", "acid", "lightning", "nether" }
local ANY = 0x47F
local CRITICAL_STRIKE, CRIPPLING_BLOW, ARMOR_RENDING, ALWAYS_CRITICAL, IGNORE_ALL_ARMOR = 0x1, 0x2, 0x4, 0x40000000, 0x80000000
M.TYPES = NAMES

-- What the catalogs hold of creature `o`: { res = its resistance by type, arm = its armor by type, kind = its
-- creature type }, or nil when neither has it. The server's own catalog comes first.
local profiles = setmetatable({}, { __mode = "k" })   -- catalog -> its profiles read so far, by number
local function profile(cat, n)
	local read = profiles[cat]
	if read == nil then
		read = {}
		profiles[cat] = read
	end
	local p = read[n]
	if p == nil then
		local s = cat.p[n]
		p = false
		if type(s) == "string" and #s >= 57 then
			p = { res = {}, arm = {}, kind = tonumber(string.sub(s, 57)) or 0 }
			for i = 1, 8 do
				p.res[i] = (tonumber(string.sub(s, i * 3 - 2, i * 3)) or 100) / 100
				p.arm[i] = tonumber(string.sub(s, 21 + i * 4, 24 + i * 4)) or 0
			end
		end
		read[n] = p
	end
	return p or nil
end
function M.creature(o)
	local w = o ~= nil and o.wcid or nil
	if w == nil then
		return nil
	end
	local own = server().own
	local n = own ~= nil and type(own.c) == "table" and own.c[w] or nil
	if n ~= nil and type(own.p) == "table" then
		return profile(own, n)
	end
	n = type(WEAK.c) == "table" and WEAK.c[w] or nil
	return n ~= nil and profile(WEAK, n) or nil
end
-- A creature the catalog does not have: nothing resisted, no armor, no type. Weapons are still told apart by what
-- they are.
local UNKNOWN = { res = { 1, 1, 1, 1, 1, 1, 1, 1 }, arm = { 0, 0, 0, 0, 0, 0, 0, 0 }, kind = 0 }

-- The share of a weapon hit that armor of level `al` lets through (SkillFormula.CalcArmorMod).
local function armor_share(al)
	if al > 0 then
		return (200 / 3) / (al + 200 / 3)
	elseif al < 0 then
		return 1 - al / (200 / 3)
	end
	return 1
end
M.armor_share = armor_share

-- The share of a plain weapon hit creature `o` takes by damage type, in BITS' order, or nil.
function M.weakness(o)
	local c = M.creature(o)
	if c == nil then
		return nil
	end
	local out = {}
	for i = 1, 8 do
		out[i] = c.res[i] * armor_share(c.arm[i])
	end
	return out
end

-- The share of a plain hit creature `o` takes from a weapon of damage types `bits` (the best of them), or nil.
function M.weapon_mult(o, bits)
	local p = M.weakness(o)
	if p == nil or type(bits) ~= "number" or bits == 0 then
		return nil
	end
	local best = nil
	for i = 1, 8 do
		if bit32.band(bits, BITS[i]) ~= 0 and (best == nil or p[i] > best) then
			best = p[i]
		end
	end
	return best
end

-- The character's base skills by number (Alchemy 38, War Magic 34, Void Magic 43, Missile Weapons 47, Heavy, Light
-- and Finesse Weapons 44 to 46, Two Handed Combat 41), read again every few seconds: they rise as it plays.
local skills, skills_at = nil, -1
local function base_skill(id)
	local t = now()
	if skills == nil or t - skills_at > 5 or t < skills_at then
		skills, skills_at = {}, t
		for _, sk in ipairs(M.skills() or {}) do
			if sk.id ~= nil then
				skills[sk.id] = tonumber(sk.base) or tonumber(sk.current) or 0
			end
		end
	end
	return skills[id] or 0
end

-- The base skill weapon `f` strikes with, for damage type number `i`, and the kind of its imbue formulas.
local function skill_of(f, i)
	if f.bomb then
		local bombs = server().bombs
		return base_skill(bombs ~= nil and bombs.skill or 47), "missile"
	elseif f.kind == "magic" then
		return base_skill(i == 8 and 43 or 34), "magic"
	elseif f.kind == "missile" then
		return base_skill(47), "missile"
	end
	local id = f.skill
	if id == 44 or id == 45 or id == 46 or id == 41 then
		return base_skill(id), "melee"
	end
	return math.max(base_skill(44), base_skill(45), base_skill(46), base_skill(41)), "melee"
end

-- What the imbues give at base skill `b` (WorldObject_Weapon: GetRendingMod, GetArmorRendingMod,
-- GetCriticalStrikeMod, GetCripplingBlowMod): a rend's multiplier of the damage type, the share of armor Armor
-- Rending leaves, Critical Strike's chance of a critical hit, Crippling Blow's multiplier of one. Melee skills count
-- to 400, the others to 360.
function M.imbues(kind, b)
	if kind == "melee" then
		b = math.min(b, 400)
		return math.max(1, math.min(2.5, b / 160)), 1 - math.max(0, b - 160) / 400, math.max(0, b - 100) / 600,
			math.max(1, (b - 40) / 60)
	end
	b = math.min(b, 360)
	return math.max(1, math.min(2.5, b / 144)), kind == "missile" and 1 - math.max(0, b - 144) / 360 or 1,
		math.max(0, b - 60) / 600, math.max(1, b / 60)
end

-- Weapon buffs. A weapon's own spells go on its wielder while it is wielded (a loot weapon's Blood Drinker, its
-- Blood Thirst cantrip), beside the buffs the character casts on itself. Of one spell category only the strongest
-- counts (the weapon's Blood Drinker II adds nothing under the character's own VII); a cantrip is a category of
-- its own and adds to it (EnchantmentManager.GetDamageBonus and GetElementalDamageMod: the top layer of each
-- category, summed).
-- The character's enchantments of those spells, by kind and category: `timed`, the ones that run out (cast by the
-- character or on it), which a weapon taken up next would have too; `all`, with those that do not run out (put on
-- by what is wielded now).
local auras, auras_at = nil, -1
local function player_auras()
	local t = now()
	if auras == nil or t - auras_at > 3 or t < auras_at then
		auras, auras_at = { timed = { d = {}, e = {}, m = {} }, all = { d = {}, e = {}, m = {} } }, t
		for _, e in ipairs(M.enchantments() or {}) do
			local id = e.spell
			for _, k in ipairs(KINDS) do
				local v = id ~= nil and buff_of(k, id) or nil
				if v ~= nil then
					local cat = e.category or id
					if (auras.all[k][cat] or 0) < v then
						auras.all[k][cat] = v
					end
					if e.remaining ~= nil and (auras.timed[k][cat] or 0) < v then
						auras.timed[k][cat] = v
					end
				end
			end
		end
	end
	return auras
end
local NONE = {}
-- What two sets of buffs add together: of each category the stronger, summed.
local function together(own, aura)
	local sum = 0
	for cat, v in pairs(own) do
		local a = aura[cat]
		sum = sum + ((a ~= nil and a > v) and a or v)
	end
	for cat, a in pairs(aura) do
		if own[cat] == nil then
			sum = sum + a
		end
	end
	return sum
end
-- What the buffs add to weapon `f` of kind `k` while it is wielded: its own spells' and the character's own.
local function buffs(f, k)
	if f.plain then
		return 0
	end
	return together(f.own ~= nil and f.own[k] or NONE, player_auras().timed[k])
end

-- An Alchemist's bomb leaves a vulnerability of its own damage type on what it hits, its level by the loot tier the
-- bomb dropped at (AcxBombWcids.DebuffLevelByTier: tiers 1 to 8 give x1.25, 1.75, 2.0, 2.5, 2.5, 2.85, 2.85, 2.85);
-- a Nether bomb, whose type has no vulnerability, leaves Imperil (50 armor off at tier 1, more after, held to the
-- server's cap). The appraisal does not tell the tier, so it is judged from the Alchemy the bomb asks for (the loot
-- scripts: 250 at tiers 2 and 3, 270 at 3 and 4, 290 at 4, 315 at 5 and 6, 335 and more from 6).
local TIER_VULN = { 1.25, 1.75, 2.0, 2.5, 2.5, 2.85, 2.85, 2.85 }
local function bomb_vuln(f)
	if f.tier ~= nil and TIER_VULN[f.tier] ~= nil then
		return TIER_VULN[f.tier]
	end
	local w = f.wield or 0
	if w >= 335 then
		return 2.85
	elseif w >= 290 then
		return 2.5
	elseif w >= 270 then
		return 2.25
	elseif w >= 250 then
		return 1.9
	end
	return 1.5
end
local function bomb_imperil(f)
	local own = server().own
	local cap = tonumber(own ~= nil and own.imperil or WEAK.imperil) or 75
	if f.tier ~= nil and TIER_VULN[f.tier] ~= nil then
		return math.min(cap, f.tier == 1 and 50 or 200)
	end
	return math.min(cap, (f.wield or 0) >= 250 and 200 or 50)
end

-- A spell's highest damage over its average: a critical spell adds half its highest damage (SpellProjectile).
local SPELL_PEAK = 1.2

-- Weapon `f` against creature profile `c` with damage type number `i`.
local function one(c, f, i, ctx)
	local rules = server().rules
	local bit = BITS[i]
	local im = f.imbued or 0
	local b, formulas = skill_of(f, i)
	local rend, armor_left, strike, cripple = M.imbues(formulas, b)
	-- Resistance: a rend, a cleave and a vulnerability do not add up; the largest counts (Creature.GetResistanceMod).
	local up = 1
	if f.rtype ~= nil and bit32.band(f.rtype, bit) ~= 0 then
		up = 1 + (f.rmod or 1)
	end
	if bit32.band(im, REND[i]) ~= 0 and rend > up then
		up = rend
	end
	if f.bomb and i ~= 8 then
		up = math.max(up, bomb_vuln(f))
	end
	local on = ctx.on and ctx.on[bit]
	if on ~= nil and on > up then
		up = on
	end
	local s = c.res[i] * up
	local chance, hard = f.crit, f.critx or 1
	if bit32.band(im, CRIPPLING_BLOW) ~= 0 and cripple > hard then
		hard = cripple
	end
	if f.kind == "magic" then
		-- A caster's elemental bonus is for spells of its own element; Spirit Drinker and Spirit Thirst add to it
		-- (GetCasterElementalDamageModifier).
		if bit32.band(f.damage or 0, bit) ~= 0 then
			s = s * ((f.emod or 1) + buffs(f, "e"))
		end
		chance = chance or 0.05
		if bit32.band(im, CRITICAL_STRIKE) ~= 0 then
			chance = math.max(chance, strike, 0.05)
		end
		s = s * (1 + math.min(1, chance) * 0.5 * hard * SPELL_PEAK)
	else
		local al = c.arm[i]
		if f.bomb and i == 8 then
			al = al - bomb_imperil(f)
		end
		if al > 0 then
			local left = 1
			if bit32.band(im, ARMOR_RENDING) ~= 0 then
				left = armor_left
			end
			if f.cleave ~= nil and f.cleave < left then
				left = f.cleave
			end
			if bit32.band(im, IGNORE_ALL_ARMOR) ~= 0 and left > rules.ignore_all_armor then
				left = rules.ignore_all_armor
			end
			al = al * left
		end
		if bit32.band(im, IGNORE_ALL_ARMOR) ~= 0 and rules.ignore_all_armor <= 0 then
			al = 0   -- stock ACE: armor is not looked at
		end
		s = s * armor_share(al)
		chance = chance or 0.1
		if bit32.band(im, CRITICAL_STRIKE) ~= 0 then
			chance = math.max(chance, strike, 0.1)
		end
		if bit32.band(im, ALWAYS_CRITICAL) ~= 0 then
			chance = 1
		end
		chance = math.min(1, chance)
		-- A critical hit is the weapon's highest damage, times one and its multiplier; any other is its average.
		local v = math.max(0, math.min(1, f.var or 0.5))
		s = s * ((1 - chance) + chance * (1 + hard) / (1 - v / 2))
	end
	if f.slayer ~= nil and f.slayer ~= 0 and f.slayer == c.kind then
		s = s * (f.slayerx or rules.loot_slayer)
	end
	return s
end

local NO_CTX = {}

-- The damage types weapon `f` can strike with, as bits. A launcher strikes with its ammunition's type; ammunition
-- of no type of its own (prismatic) takes the launcher's element, else pierces (DamageEvent.GetBaseDamage).
local function types_of(f, ctx)
	if f.kind == "magic" then
		return ctx.types or 0
	end
	local d = bit32.band(f.damage or 0, ANY)
	if f.launcher then
		local ammo = bit32.band(ctx.ammo or 0, ANY)
		if ammo ~= 0 then
			return ammo
		end
		return d ~= 0 and d or 0x2
	end
	return d
end

-- The score of weapon `f` (see M.facts) against creature `o`, and the number of the damage type it is for (the
-- weapon's best against it), or nil when it has none to strike with.
--   ctx.only   a damage type bit: nothing else counts (the monster's row names its damage type)
--   ctx.types  the damage types the character has an attack spell of, as bits (a caster is scored by its best)
--   ctx.ammo   the damage type bits of the ammunition in use (a launcher's); ctx.ammo_top, ctx.ammo_var: its
--              highest damage and its variance
--   ctx.on     the vulnerabilities on the monster now, { [bit] = multiplier }
function M.score(o, f, ctx)
	ctx = ctx or NO_CTX
	local c = M.creature(o) or UNKNOWN
	local bits = types_of(f, ctx)
	local best, best_i = nil, nil
	for i = 1, 8 do
		local bit = BITS[i]
		if bit32.band(bits, bit) ~= 0 and (ctx.only == nil or ctx.only == bit) then
			local s = one(c, f, i, ctx)
			if best == nil or s > best then
				best, best_i = s, i
			end
		end
	end
	return best, best_i
end

-- The weapon's average hit, as far as the weapon decides it, comparable among weapons of one kind (BaseDamageMod):
-- its highest damage plus what Blood Drinker and Blood Thirst add (its own spells' and the character's own buffs),
-- less half its variance; a thrown weapon's or a bomb's times its modifier. A launcher's is its ammunition's highest
-- damage, plus the launcher's own damage, its elemental bonus when it strikes with its own element and those
-- buffs, all times its modifier.
local function average_hit(f, ctx, i)
	if f.kind == "magic" then
		return nil
	end
	local plus = buffs(f, "d")
	local mod = (f.mod or 1) + buffs(f, "m")
	if f.launcher then
		local arrow = ctx.ammo_top
		if arrow == nil then
			return nil
		end
		local own = bit32.band(f.damage or 0, BITS[i]) ~= 0
		return (arrow + (f.extra or 0) + (own and (f.bonus or 0) or 0) + plus) * mod * (1 - (ctx.ammo_var or 0) / 2)
	end
	if f.top == nil then
		return f.hit
	end
	return (f.top + plus) * (1 - (f.var or 0) / 2) * (f.kind == "missile" and mod or 1)
end

-- Of `list` ({ item =, f =, held = } each), the weapon to fight creature `o` with, and a line saying why. The weapon
-- in hand stays unless another is a tenth better: a change costs seconds of the fight. But a weapon that is the
-- better one, by less than that, on three monsters running is better all round (the same weapon with a stronger
-- cantrip, say), and is taken up: the change is paid for once.
local passed = { id = nil, n = 0, last = nil }
function M.pick(o, list, ctx)
	ctx = ctx or NO_CTX
	local scored = {}
	for pass = 1, 2 do
		for _, c in ipairs(list) do
			local s, i = M.score(o, c.f, ctx)
			if s ~= nil then
				table.insert(scored, { item = c.item, f = c.f, held = c.held, s = s, i = i })
			end
		end
		-- No weapon strikes with the type the row names: the best of what there is.
		if #scored > 0 or ctx.only == nil then
			break
		end
		local wide = {}
		for k, v in pairs(ctx) do
			wide[k] = v
		end
		wide.only = nil
		ctx = wide
	end
	if #scored == 0 then
		return nil, nil
	end
	-- The average hit counts when every weapon has one and all are of one kind.
	local with_hit = true
	for _, c in ipairs(scored) do
		c.hit = average_hit(c.f, ctx, c.i)
		if c.hit == nil or c.hit <= 0 or c.f.kind ~= scored[1].f.kind then
			with_hit = false
		end
	end
	local best, held = nil, nil
	for _, c in ipairs(scored) do
		c.total = c.s * (with_hit and c.hit or 1)
		if best == nil or c.total > best.total then
			best = c
		end
		if c.held then
			held = c
		end
	end
	local kept = held ~= nil and held ~= best and held.total >= best.total * 0.9
	local steady = false
	if kept then
		local oid = o ~= nil and o.id or nil
		if passed.id ~= best.item.id then
			passed.id, passed.n, passed.last = best.item.id, 0, nil
		end
		if oid ~= nil and oid ~= passed.last then
			passed.n, passed.last = passed.n + 1, oid
		end
		if passed.n >= 3 then
			kept, steady = false, true
		end
	end
	if not kept then
		passed.id, passed.n, passed.last = nil, 0, nil
	end
	local chosen = kept and held or best
	local why = string.format("%s (%s, %.2f)", tostring(chosen.item.name), NAMES[chosen.i], chosen.total)
	local other = kept and best or held
	if other ~= nil and other ~= chosen then
		why = why .. string.format(" over %s (%s, %.2f)", tostring(other.item.name), NAMES[other.i], other.total)
	end
	if steady then
		why = why .. ", the better one three monsters running"
	end
	return chosen.item, why, chosen.i
end

-- The element to cast at creature `o` with caster `f` in hand, of those the character has an attack spell of
-- (`types`, as bits): its name ("fire", ...), or nil.
function M.spell_type(o, f, types, on)
	local _, i = M.score(o, f, { types = types, on = on })
	return i ~= nil and NAMES[i] or nil
end

-- The bits of a list of damage type names.
function M.bits_of(names)
	local out = 0
	for _, n in ipairs(names or {}) do
		for i = 1, 8 do
			if NAMES[i] == n then
				out = bit32.bor(out, BITS[i])
			end
		end
	end
	return out
end

-- What a weapon is, for the score, read off its appraisal (asked for when the client holds none) and kept a quarter
-- hour (a weapon is tinkered and imbued now and then):
--   kind     "melee", "missile" (launchers, thrown weapons, bombs) or "magic" (a caster); launcher: it takes ammunition
--   damage   its damage type bits (a caster's: the element its bonus is for); imbued: its imbued effects
--   crit     its chance of a critical hit when it has its own (Biting Strike); critx: its multiplier of one (Crushing Blow)
--   cleave   the share of armor Armor Cleaving leaves; rtype, rmod: the damage type and size of a resistance cleave
--   slayer   the creature type it slays; slayerx: by how much
--   top      its highest damage, without what buffs add; var: its damage variance
--   own      what its own spells add while it is wielded, by kind (d, e, m) and spell category
--   plain    it takes no buffs (it cannot be enchanted, or it is ammunition)
--   mod, bonus, extra   a launcher's damage modifier, elemental damage bonus and own damage; emod: a caster's
--            elemental damage modifier
--   bomb     an Alchemist's damage bomb; tier: its loot tier where the server tells it; wield: the skill level it asks
--   skill    the number of its weapon skill
local FACTS_LIFE = 900
local facts = {}
local asked_at = -10
forget = function()
	facts = {}
end
local X_INT, X_FLOAT = 0x0D000000, 0x0A000000

function M.facts(w)
	local id = w.id
	local t = now()
	local rules, bombs = server().rules, server().bombs
	local f = facts[id]
	if f ~= nil and t >= f.at and t - f.at < FACTS_LIFE then
		return f
	end
	-- Old ones are read anew one at a time, seconds apart: an appraisal is a wait on the server, and a fight is on.
	if f ~= nil and t >= asked_at and t - asked_at < 3 then
		return f
	end
	-- Always asked for anew where it can be: an appraisal tells a weapon's damage with the buffs on it at that
	-- moment, so one from some earlier time cannot be told from the weapon's own figures.
	local a = nil
	local asked = false
	if coroutine.isyieldable() then
		asked_at = t
		local ok, v = M.pawait(act.appraise(id))
		heavy(40)   -- the answer is a whole appraisal
		if ok and type(v) == "table" then
			a = v
		end
		asked = true
	end
	if a == nil then
		a = w:appraisal()
	end
	local ints, floats = a and a.ints or {}, a and a.floats or {}
	local class = w.class
	local wcid = w.wcid
	-- The appraisal's damage figures count the buffs on the wielder when the weapon is wielded (WeaponProfile,
	-- AppraiseInfo): those are taken off again, to have the weapon's own.
	local on = w.wielder ~= nil and w.wielder == game.player.id and player_auras().all or nil
	local function less(shown, k, least)
		if shown == nil or on == nil then
			return shown
		end
		local own = shown - together(NONE, on[k])
		return own >= least and own or shown
	end
	local imbued = 0
	for _, k in ipairs({ 179, 303, 304, 305, 306 }) do
		imbued = bit32.bor(imbued, bit32.band(ints[k] or 0, 0xFFFFFFFF))
	end
	f = { at = t, damage = ints[45] or w:int(X_INT + 33) or 0, imbued = imbued, wcid = wcid, own = { d = {}, e = {}, m = {} } }
	-- Its own spells that raise its hit (the appraisal lists the buffs on it now too, marked with the top bit).
	for _, sid in ipairs(a and a.spells or {}) do
		if type(sid) == "number" and sid > 0 and sid < 0x80000000 then
			for _, k in ipairs(KINDS) do
				local v = buff_of(k, sid)
				if v ~= nil then
					local sp = magic.spell(sid)
					local cat = sp ~= nil and sp.category or sid
					if (f.own[k][cat] or 0) < v then
						f.own[k][cat] = v
					end
				end
			end
		end
	end
	f.plain = (ints[36] or 0) >= 9999 or nil
	f.kind = class == "WandStaffOrb" and "magic" or (class == "MissileWeapon" and "missile" or "melee")
	f.crit, f.critx = floats[147], floats[136]
	local cleave = floats[155]
	if cleave ~= nil then
		if cleave < 1 and rules.armor_cleave_as_is then
			f.cleave = cleave
		else
			-- the game's own cleaving weapons: by the highest level among the weapon's spells (GetArmorCleavingMod)
			local level = 0
			for _, sid in ipairs(a and a.spells or {}) do
				local sp = magic.spell(sid)
				if sp ~= nil and (sp.level or 0) > level then
					level = sp.level
				end
			end
			f.cleave = 1 - (0.1 + level * 0.05)
		end
	end
	if ints[263] ~= nil and ints[263] ~= 0 then
		f.rtype, f.rmod = ints[263], floats[157] or 1
	end
	if ints[166] ~= nil and ints[166] ~= 0 then
		f.slayer, f.slayerx = ints[166], floats[138] or slayer_of(wcid) or rules.loot_slayer
	end
	f.skill = w:int(X_INT + 32)
	if ints[159] ~= nil and (ints[158] == 1 or ints[158] == 2) then
		f.wield = ints[160]
	end
	if f.kind == "magic" then
		f.emod = less(floats[152], "e", 1)
	else
		local top, var, mod = w:int(X_INT + 34), w:float(X_FLOAT + 11), w:float(X_FLOAT + 14)
		if w:int(X_INT + 15) == 3 then
			f.plain = true   -- ammunition: its figures are its own
		elseif not f.plain then
			top, mod = less(top, "d", 1), less(mod, "m", 0.01)
		end
		f.var = var
		if f.kind == "missile" then
			f.bomb = bombs ~= nil and wcid ~= nil and wcid >= bombs.first and wcid <= bombs.last or nil
			-- A launcher names the ammunition it takes in its public description (ammunition names its own kind
			-- there too, and is told apart by its use, 3). An ACX thrown weapon or bomb names none there.
			f.launcher = (w:int(X_INT + 17) or 0) ~= 0 and w:int(X_INT + 15) ~= 3 or nil
			f.bonus = ints[204] or 0
			if f.bomb and bombs.tier ~= nil then
				-- its loot tier, where the server tells it
				local ok, tier = pcall(function()
					return w:did(bombs.tier)
				end)
				f.tier = ok and tier or nil
			end
		end
		f.mod = mod or 1
		if f.launcher then
			f.extra = (top or 0) > 0 and top or 0   -- a launcher's own damage is added to its arrow's
		elseif (top or 0) > 0 then
			f.top = top
		end
	end
	-- Kept only when read off an appraisal asked for just now: one from before (all there is outside a task) may
	-- show the weapon as it was with other buffs on it.
	if asked then
		facts[id] = f
	end
	return f
end

-- For tests and `/tank acx`.
function M.state()
	return { work = work, gen = gen, limit = LIMIT, stats = S }
end

return M
