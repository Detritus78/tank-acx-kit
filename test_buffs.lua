-- Tests of the armor's banes cast once (patch_tank.py's BUFFS_PRE), run on a built buffs.lua with the client mocked:
--     lua test_buffs.lua BUILD/buffs.lua
-- The mock server does what ACEmulator does: a bane cast on the character lands on every enchantable piece worn, one
-- cast on a piece lands on that piece, and a piece that cannot be enchanted refuses it. Appraisals asked for are
-- counted: the armor's banes ask for none.
local path = assert(arg[1], "usage: lua test_buffs.lua BUILD/buffs.lua")

local ME = 0x50000001
local now, casts, lines, worn, state, no_buff, asked, said_cast = 0, {}, {}, {}, {}, {}, 0, {}
os.clock = function() return now end

local FAMILIES = {}
local function future(...)
	local r = table.pack(...)
	return function() return table.unpack(r, 1, r.n) end
end
pawait = function(f) return f() end
__acx = { ipairs = ipairs, pawait = pawait, await = pawait, sleep = function() end, find = function() return {} end,
	items = function() return worn end, breathe = function() end,
	enchantments = function() return game.player.enchantments end, skills = function() return game.player.skills end }

package.preload["settings"] = function()
	local v = { BuffItems = true, EnableBuffing = true, MaxSpellLevel = 8, ["SpellDiffExcessThreshold-Buff"] = 20,
		ItemBuffMinutes = 60, BuffProfile_Banes = "All", BuffProfile_Prots = "All", RebuffTimeRemainingSeconds = 300,
		IdleBuffTopoffTimeSeconds = 600, BuffCastRecast_Seconds = 0, BuffCastRecastReset_Seconds = 0 }
	return { get = function(k) return v[k] end, list = function() return {} end,
		listed = function(name, value) return name == "NoBuffItems" and no_buff[value] == true end }
end
package.preload["spells"] = function()
	return { SCHOOL_SKILL = {}, want = function() end, skill = function() return 400 end,
		duration = function() return 3600 end,
		category_of = function(f)
			if FAMILIES[f] == nil then
				local n = 0
				for _ in pairs(FAMILIES) do n = n + 1 end
				FAMILIES[f] = 100 + n
			end
			return FAMILIES[f]
		end,
		best = function(f) return { id = 1000 + require("spells").category_of(f), name = f .. " VII", level = 7, school = 3 } end }
end
magic = {
	spell = function(id) return { category = id - 1000, level = 7 } end,
	cast = function(id, target)
		table.insert(casts, { id = id, target = target })
		if target == ME then
			for _, it in ipairs(worn) do
				if it.wielder == ME and it.enchantable then state[it.id][id] = true end
			end
			return future(true)
		end
		for _, it in ipairs(worn) do
			if it.id == target then
				if not it.enchantable then return future(false, "refused (0x03FF)") end
				state[it.id][id] = true
				return future(true)
			end
		end
		return future(false, "refused (0x0403)")
	end,
}
act = { appraise = function(id)
	asked = asked + 1
	for _, it in ipairs(worn) do
		if it.id == id then
			it.seen = {}
			for sid in pairs(state[id]) do table.insert(it.seen, sid + 0x80000000) end
		end
	end
	return future(true)
end }
store = { character = {} }
game = { player = { id = ME, enchantments = {} }, player_int = function() return math.floor(now) end,
	inventory = { items = function() return worn end } }

local function wear(n, unenchantable)
	worn, state, casts, lines, no_buff, asked, said_cast = {}, {}, {}, {}, {}, 0, {}
	store.character = {}
	for i = 1, n do
		local it = { id = 0x80000000 + i, name = "Piece " .. i, class = "Armor", wielder = ME, seen = {},
			enchantable = not (unenchantable and unenchantable[i]) }
		it.appraisal = function(self) return { spells = self.seen } end
		state[it.id] = {}
		table.insert(worn, it)
	end
	-- something in the pack and a weapon in hand: neither is armor
	table.insert(worn, { id = 0x80000100, name = "Pack item", class = "Armor", wielder = 0, seen = {} })
end

local B
local function fresh()
	package.loaded["settings"], package.loaded["spells"] = nil, nil
	B = dofile(path)
	B.next_self = function() return nil end
	B.note = function(fmt, ...) table.insert(lines, string.format(fmt, ...)) end
	now = now + 10000
end

-- Tank's loop: ask what is needed, cast it; a second goes by each turn
local function run()
	for _ = 1, 5000 do
		now = now + 1
		local w = B.needed(false)
		if w then
			local _, line = B.cast(w)
			table.insert(said_cast, tostring(line))
		elseif B.step == nil and B.force == nil then
			return
		end
	end
	error("the buffing never came to rest")
end

local function count(pred)
	local n = 0
	for _, c in ipairs(casts) do
		if pred(c) then n = n + 1 end
	end
	return n
end
local function said(text)
	for _, l in ipairs(lines) do
		if string.find(l, text, 1, true) then return true end
	end
	return false
end
local function covered()
	for _, it in ipairs(worn) do
		if it.wielder == ME and it.enchantable then
			local n = 0
			for _ in pairs(state[it.id]) do n = n + 1 end
			if n ~= 8 then return false end
		end
	end
	return true
end

local passed, failed = 0, 0
local function check(what, ok)
	if ok then passed = passed + 1 else failed = failed + 1; print("FAIL: " .. what) end
end

-- 1. Nine pieces: eight casts, all on the character, every piece covered and noted, nothing appraised
wear(9); fresh(); run()
check("nine pieces: 8 casts", #casts == 8)
check("nine pieces: all on the character", count(function(c) return c.target == ME end) == 8)
check("nine pieces: every piece has all eight", covered())
check("nine pieces: no appraisal asked for", asked == 0)
local noted = 0
for _ in pairs(store.character.tank_item_buffs or {}) do noted = noted + 1 end
check("nine pieces: 72 notes kept (9 x 8)", noted == 72)
check("nine pieces: the cast is told as 'on all your armor'", string.find(said_cast[1] or "", "on all your armor", 1, true) ~= nil)
check("nine pieces: nothing said of an appraisal", not said("in its appraisal"))
casts = {}; now = now + 60; run()
check("nine pieces: nothing cast again a minute later", #casts == 0)
casts = {}; now = now + 3600; run()
check("nine pieces: an hour later, 8 casts again", #casts == 8 and count(function(c) return c.target == ME end) == 8)

-- 2. The first piece cannot be enchanted: still eight casts, none twice
wear(6, { [1] = true }); fresh(); run()
check("unenchantable first piece: 8 casts", #casts == 8)
check("unenchantable first piece: none cast twice", not said("casting it again"))
check("unenchantable first piece: the others covered", covered())

-- 3. A piece the player listed as never to buff: left out of the notes, still eight casts
wear(4); fresh(); no_buff["Piece 2"] = true; run()
check("NoBuffItems piece: 8 casts", #casts == 8)
check("NoBuffItems piece: no note kept for it", store.character.tank_item_buffs[tostring(worn[2].id) .. ":Impenetrability"] == nil)

-- 4. A force buff: eight casts, then done
wear(5); fresh(); run(); casts, lines = {}, {}
B.start_force(); run()
check("force buff: 8 casts", #casts == 8)
check("force buff: said done", said("force buff: done, 8 buffs cast"))

-- 5. A shield taken up later: eight casts for it, and none when it is put away and taken up again
wear(5); fresh(); run(); casts = {}
local shield = { id = 0x80000200, name = "Shield", class = "Armor", wielder = ME, seen = {}, enchantable = true }
shield.appraisal = function(self) return { spells = self.seen } end
state[shield.id] = {}
table.insert(worn, shield); now = now + 5; run()
check("shield taken up: 8 casts", #casts == 8 and count(function(c) return c.target == ME end) == 8)
check("shield taken up: it has all eight", covered())
casts = {}; shield.wielder = 0; now = now + 5; run(); shield.wielder = ME; now = now + 5; run()
check("shield put away and taken up again: nothing cast", #casts == 0)

print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
