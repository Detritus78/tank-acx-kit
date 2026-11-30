-- Unit tests for acx.lua under plain Lua 5.4 with a mock of the Pyreal plugin host (run: lua test_acx.lua).
table.clear = table.clear or function(t) for k in pairs(t) do t[k] = nil end end
local hostcalls, frame_time, sleeps, saved = 0, 100.0, 0, nil
local real_clock = os.clock
os.clock = function() hostcalls = hostcalls + 1; return frame_time end
local props = {}   -- id -> { name=..., wielder=..., class=... }
local raw_meta = {}
local methods = {
	int = function(self, key) hostcalls = hostcalls + 1; return rawget(self, "id") * 1000 + key end,
	distance = function(self) hostcalls = hostcalls + 1; return rawget(self, "id") / 10 end,
}
raw_meta.__index = function(o, k)
	if methods[k] then return methods[k] end
	hostcalls = hostcalls + 1
	return props[rawget(o, "id")][k]
end
local function object(id) return setmetatable({ id = id }, raw_meta) end
local N = 330
for id = 1, N do props[id] = { name = "Item " .. id, wielder = (id <= 15) and 7 or nil, class = (id % 50 == 0) and "ManaStone" or "Misc", stack = 1 } end
game = { player = { name = "Tester", id = 7 },
	inventory = { items = function() hostcalls = hostcalls + 1; local t = {}; for id = 1, N do t[id] = object(id) end; return t end },
	world = { find = function(_, filter, pred) hostcalls = hostcalls + 1; local t = {}; for id = 1, 5 do t[id] = object(id) end; return t end } }
task = { sleep = function(ms) sleeps = sleeps + 1; coroutine.yield("sleep", ms) end }
pawait = function(p) coroutine.yield("await"); return true, p, nil end
await = function(p) coroutine.yield("await"); return p end
files = { save_data = function(name, text) saved = { name = name, text = text } end }

bit32 = bit32 or { band = function(a, b) return a & b end, bor = function(a, b) return a | b end }
local real_require = require
-- The layer is tested against a small fixed catalog (test_weak.lua), not the server's: the arithmetic is what is
-- checked, and it must not start failing because a monster was rebalanced or the catalog is another server's.
local world_name = "Project ACX Preview"
session = { info = function() hostcalls = hostcalls + 1; return { world = world_name, phase = "in_world" } end }
require = function(name)
	if name == "acxweak" then return dofile("test_weak.lua") end
	if name == "acxservers" then return { "acxweak_test", "acxweak_missing" } end
	if name == "acxweak_test" then return dofile("test_weak_server.lua") end
	if name == "acxweak_missing" then error("no such module") end
	return real_require(name)
end
local A = dofile("acx.lua")
local fails = 0
local function check(name, cond, extra) if cond then print("ok   " .. name) else fails = fails + 1; print("FAIL " .. name .. (extra and (": " .. tostring(extra)) or "")) end end
-- drive a function as a task, advancing a frame at each yield; returns number of resumes
local function run(fn)
	local co = coroutine.create(fn)
	local resumes = 0
	while coroutine.status(co) ~= "dead" do
		resumes = resumes + 1
		local ok, err = coroutine.resume(co)
		if not ok then error(err) end
		frame_time = frame_time + 0.004
	end
	return resumes
end

-- 1. snapshot: second read of a property costs no host call
hostcalls = 0
local items = A.items()
check("items() returns every item", #items == N, #items)
local before = hostcalls
local n1 = items[20].name; local mid = hostcalls; local n2 = items[20].name
check("first read asks the host once", mid - before == 1, mid - before)
check("second read asks nothing", hostcalls == mid and n1 == "Item 20" and n2 == "Item 20")
check("a nil property is kept as nil", items[20].wielder == nil and items[20].wielder == nil)
local h = hostcalls; local _ = items[20].wielder
check("a kept nil asks nothing", hostcalls == h)
check("same list within the span", A.items() == items)

-- 2. shape: a handle copies as { id = n } and passes for an object
local keys = 0; for k in pairs(items[3]) do keys = keys + 1 end
check("a handle holds only its id", keys == 1 and rawget(items[3], "id") == 3 and getmetatable(items[3]) ~= nil)
check("methods get the handle's id", items[4]:int(5) == 4005 and items[40]:distance() == 4.0)
check("handles are read-only", not pcall(function() items[3].name = "x" end))
check("tostring", tostring(items[255]) == "object 0x000000FF")

-- 3. a wait drops what was kept
run(function()
	local a = A.items(); local _ = a[1].name
	local h0 = hostcalls
	A.sleep(100)
	local b = A.items()
	check("a new list after task.sleep", a ~= b)
	local _ = b[1].name
	check("the read after a wait asks the host", hostcalls > h0 + 1)
	local ok, v, extra = A.pawait("P")
	check("pawait answers what the host's does", ok == true and v == "P" and extra == nil and select("#", A.pawait("Q")) == 3)
end)

-- 4. a tick's worth of loops: host calls, pauses, and nothing skipped
local function tick_like(ipairs_fn, items_fn)
	local seen = 0
	for loop = 1, 40 do
		for _, it in ipairs_fn(items_fn()) do
			if it.wielder == 7 and it.name ~= nil then seen = seen + 1 end
			if it.class == "ManaStone" then seen = seen + 1 end
		end
	end
	return seen
end
hostcalls = 0
local plain = tick_like(ipairs, game.inventory.items)
local vanilla_calls = hostcalls
hostcalls, sleeps = 0, 0
local got
local resumes = run(function() A.tick(); got = tick_like(A.ipairs, A.items) end)
check("same answer as the plain loops", got == plain, tostring(got) .. " vs " .. tostring(plain))
check("far fewer host calls", hostcalls < vanilla_calls / 10, hostcalls .. " vs " .. vanilla_calls)
check("the work was spread over frames", resumes > 1 and sleeps == resumes - 1, resumes)
print(string.format("     vanilla %d host calls in one entry; with acx %d host calls over %d entries (most work between pauses %.0f of %d)",
	vanilla_calls, hostcalls, resumes, A.state().stats.max, A.state().limit))

-- 5. where a pause is impossible, the loop runs straight through
hostcalls, sleeps = 0, 0
A.tick()
local got2 = tick_like(A.ipairs, A.items)
check("no pause outside a task, same answer", sleeps == 0 and got2 == plain)
local t = {}
for i = 1, 500 do t[i] = 500 - i end
run(function() A.tick(); for _ = 1, 30 do for _, it in A.ipairs(A.items()) do local _ = it.name end end
	table.sort(t, function(a, b) for _, it in A.ipairs(A.items()) do local _ = it.stack end return a < b end) end)
check("a loop inside a sort's comparison does not pause there", t[1] == 0 and t[500] == 499)

-- 6. time: the snapshot ends by itself, and a new frame starts the count again
A.tick(); local l1 = A.items(); frame_time = frame_time + 0.1; local l2 = A.items(); frame_time = frame_time + 0.3; local l3 = A.items()
check("kept for a tenth of a second, not for four", l1 == l2 and l2 ~= l3)
for _, it in A.ipairs(l3) do local _ = it.name end
local w1 = A.state().work; frame_time = frame_time + 0.004; A.items()
check("a new frame starts the work count again", w1 > 300 and A.state().work < 10, w1 .. " -> " .. A.state().work)

-- 7. find, ipairs over plain values, errors
local found = A.find({ monster = true })
check("find wraps its handles", #found == 5 and found[2].name == "Item 2" and found[2]:distance() == 0.2)
local sum = 0; for i, v in A.ipairs({ 5, 6, 7 }) do sum = sum + i * v end
check("ipairs over plain values", sum == 5 + 12 + 21)
check("ipairs(nil) is an error", not pcall(function() for _ in A.ipairs(nil) do end end))
local stops = 0; for _ in A.ipairs({ 1, 2, nil, 4 }) do stops = stops + 1 end
check("ipairs stops at the first nil", stops == 2)

-- 7b. weaknesses: the catalog's shares, and the best of a weapon's damage types
props[1].wcid = 24959; props[2].wcid = 99999999
local needler = A.wrap(object(1))
local sh = A.weakness(needler)
check("a creature's shares are read from the catalog", sh ~= nil and #sh == 8 and sh[2] > sh[1] and sh[6] < sh[1], sh and table.concat(sh, " "))
check("a nether weapon beats a lightning one on a Needler", A.weapon_mult(needler, 0x400) > A.weapon_mult(needler, 0x40))
check("two damage types: the better counts", A.weapon_mult(needler, 0x2 + 0x20) == sh[2])
check("unknown creature or unknown damage: nil", A.weapon_mult(A.wrap(object(2)), 0x1) == nil and A.weapon_mult(needler, 0) == nil and A.weapon_mult(needler, nil) == nil)

-- 7c. weapon scores: worked by hand from the server's rules, on a Copper Golem Kingpin (catalog: resistance slash
-- 0.33, pierce 0.50, fire 0.10, acid, lightning and nether 1.00; armor slash 60, pierce 70, lightning 60, nether 100;
-- creature type 13)
local function near(a, b) return a ~= nil and math.abs(a - b) < 0.002 end
local function skills(t) game.player.skills = {}; for id, base in pairs(t) do table.insert(game.player.skills, { id = id, name = "s" .. id, base = base, current = base + 50 }) end; frame_time = frame_time + 6 end
props[3].wcid = 27254
local golem = A.wrap(object(3))
local c = A.creature(golem)
check("the catalog's profile of a creature", c ~= nil and c.res[1] == 0.33 and c.res[2] == 0.5 and c.res[5] == 0.1 and c.arm[1] == 60 and c.arm[2] == 70 and c.arm[8] == 100 and c.kind == 13,
	c and (table.concat(c.res, " ") .. " / " .. table.concat(c.arm, " ") .. " / " .. c.kind))
local K = 200 / 3
-- imbues at base skill: the server's formulas
local r, ar, cs, cb = A.imbues("missile", 300)
check("missile imbues at base 300", near(r, 300 / 144) and near(ar, 1 - 156 / 360) and near(cs, 0.4) and near(cb, 5))
r, ar, cs, cb = A.imbues("melee", 500)
check("melee imbues stop at base 400", near(r, 2.5) and near(ar, 0.4) and near(cs, 0.5) and near(cb, 6))
r, ar, cs, cb = A.imbues("melee", 100)
check("imbues at low skill give nothing yet", r == 1 and ar == 1 and cs == 0 and cb == 1)
-- bombs (Alchemy 300)
skills({ [38] = 300 })
local lightning = { kind = "missile", bomb = true, damage = 0x40, imbued = 0, wield = 360, var = 0.5, hit = 45 }
local razor = { kind = "missile", bomb = true, damage = 0x1, imbued = 0, wield = 360, var = 0.5, hit = 45, cleave = 0.625 }
local nether = { kind = "missile", bomb = true, damage = 0x400, imbued = 0, wield = 360, var = 0.5, hit = 45, critx = 2.0 }
local plain_crit = 0.9 + 0.1 * 2 / 0.75
local s, i = A.score(golem, lightning)
check("a bomb: its own vulnerability, the armor, plain criticals", near(s, 1.0 * 2.85 * (K / (60 + K)) * plain_crit) and i == 7, s)
s, i = A.score(golem, razor)
check("a Razor bomb [AC]: the armor cut to 0.625", near(s, 0.33 * 2.85 * (K / (37.5 + K)) * plain_crit) and i == 1, s)
s, i = A.score(golem, nether)
check("a Nether bomb [CB]: Imperil, no vulnerability, criticals x3", near(s, 1.0 * (K / (25 + K)) * (0.9 + 0.1 * 3 / 0.75)) and i == 8, s)
lightning.wield = 250; s = A.score(golem, lightning); lightning.wield = 360
check("a low bomb's vulnerability is weaker", near(s, 1.9 * (K / (60 + K)) * plain_crit), s)
lightning.tier = 2; s = A.score(golem, lightning); lightning.tier = nil
check("a bomb's tier counts where the server tells it", near(s, 1.75 * (K / (60 + K)) * plain_crit), s)
-- the choice, and the weapon in hand
local function cand(name, f, held) return { item = { name = name, id = name }, f = f, held = held } end
local it, why = A.pick(golem, { cand("Razor Bomb [AC]", razor, true), cand("Lightning Bomb", lightning), cand("Nether Bomb [CB]", nether) })
check("the Lightning bomb for the golem", it.name == "Lightning Bomb" and why:find("lightning") ~= nil and why:find("over Razor") ~= nil, why)
local almost = { kind = "missile", bomb = true, damage = 0x20, imbued = 0, wield = 360, var = 0.5, hit = 45 * 0.95 * (60 + K) / (30 + K) / (60 + K) * (60 + K) }
almost.hit = 45 * 0.95 * (30 + K) / (60 + K)   -- an Acid bomb whose total comes to 95% of the Lightning bomb's
it, why = A.pick(golem, { cand("Acid Bomb", almost, true), cand("Lightning Bomb", lightning) })
check("the weapon in hand stays when another is under a tenth better", it.name == "Acid Bomb" and why:find("over Lightning") ~= nil, why)
it = A.pick(golem, { cand("Acid Bomb", almost), cand("Lightning Bomb", lightning, true) })
check("and the better one stays when it is in hand", it.name == "Lightning Bomb")
local strong = { kind = "missile", bomb = true, damage = 0x1, imbued = 0, wield = 360, var = 0.5, hit = 45 * 4, cleave = 0.625 }
it = A.pick(golem, { cand("Lightning Bomb", lightning, true), cand("Great Razor Bomb [AC]", strong) })
check("a much harder-hitting weapon wins on a worse damage type", it.name == "Great Razor Bomb [AC]")
it, why = A.pick(golem, { cand("Razor Bomb [AC]", razor), cand("Lightning Bomb", lightning) }, { only = 0x1 })
check("a row that names its damage type keeps to it", it.name == "Razor Bomb [AC]", why)
it = A.pick(golem, { cand("Lightning Bomb", lightning) }, { only = 0x10 })
check("no weapon of the row's type: the best there is", it ~= nil and it.name == "Lightning Bomb")
-- a rend against a cleave, and skill
local sword_var = 0.9 + 0.1 * 2 / 0.8
local rend_sword = { kind = "melee", damage = 0x3, imbued = 0x8, var = 0.4, skill = 44 }
local cleave_sword = { kind = "melee", damage = 0x3, imbued = 0, var = 0.4, skill = 44, rtype = 0x1, rmod = 0.3 }
skills({ [44] = 400 })
s, i = A.score(golem, rend_sword)
check("Slash Rending at base 400: x2.5, and the sword slashes", near(s, 0.33 * 2.5 * (K / (60 + K)) * sword_var) and i == 1, s)
s, i = A.score(golem, cleave_sword)
check("slash cleaving x1.3 is fixed: the sword does better piercing", near(s, 0.5 * (K / (70 + K)) * sword_var) and i == 2, s)
skills({ [44] = 200 })
s, i = A.score(golem, rend_sword)
check("the same rend at base 200 (x1.25): piercing is still better", near(s, 0.5 * (K / (70 + K)) * sword_var) and i == 2, s)
check("a rend and a vulnerability do not add up: the larger counts",
	near(A.score(golem, rend_sword, { on = { [0x1] = 2.85 } }), 0.33 * 2.85 * (K / (60 + K)) * sword_var))
-- Biting Strike (fixed) against Critical Strike (by skill)
local biting = { kind = "melee", damage = 0x2, imbued = 0, var = 0.4, skill = 44, crit = 0.15 }
local critical = { kind = "melee", damage = 0x2, imbued = 0x1, var = 0.4, skill = 44 }
skills({ [44] = 150 })
check("Biting Strike beats Critical Strike at base 150", A.score(golem, biting) > A.score(golem, critical))
skills({ [44] = 400 })
check("Critical Strike beats Biting Strike at base 400", A.score(golem, critical) > A.score(golem, biting)
	and near(A.score(golem, critical), 0.5 * (K / (70 + K)) * (0.5 + 0.5 * 2 / 0.8)))
local crushing = { kind = "melee", damage = 0x2, imbued = 0, var = 0.4, skill = 44, critx = 2.0 }
local crippling = { kind = "melee", damage = 0x2, imbued = 0x2, var = 0.4, skill = 44 }
check("Crippling Blow at base 400 (x6) beats Crushing Blow (x2)", near(A.score(golem, crippling), 0.5 * (K / (70 + K)) * (0.9 + 0.1 * 7 / 0.8))
	and near(A.score(golem, crushing), 0.5 * (K / (70 + K)) * (0.9 + 0.1 * 3 / 0.8)))
local rending = { kind = "melee", damage = 0x2, imbued = 0x4, var = 0.4, skill = 44 }
local cleaving = { kind = "melee", damage = 0x2, imbued = 0, var = 0.4, skill = 44, cleave = 0.625 }
check("Armor Rending at base 400 leaves 40% of the armor, Armor Cleaving 62.5%",
	near(A.score(golem, rending), 0.5 * (K / (28 + K)) * sword_var) and near(A.score(golem, cleaving), 0.5 * (K / (43.75 + K)) * sword_var))
-- slayers
local slayer = { kind = "melee", damage = 0x2, imbued = 0, var = 0.4, skill = 44, slayer = 13, slayerx = 1.3 }
local other = { kind = "melee", damage = 0x2, imbued = 0, var = 0.4, skill = 44, slayer = 31, slayerx = 1.3 }
check("a slayer of the creature's type, and one of another",
	near(A.score(golem, slayer), 0.5 * (K / (70 + K)) * sword_var * 1.3) and near(A.score(golem, other), 0.5 * (K / (70 + K)) * sword_var))
-- casters (War Magic 360): no armor; a critical spell adds half its highest damage
skills({ [34] = 360, [43] = 10 })
local wand = { kind = "magic", damage = 0x40, imbued = 0, emod = 1.15 }
local known = A.bits_of({ "fire", "cold", "acid", "lightning" })
s, i = A.score(golem, wand, { types = known })
check("a lightning wand casts lightning at the golem", near(s, 1.0 * 1.15 * (1 + 0.05 * 0.5 * 1.2)) and i == 7 and A.spell_type(golem, wand, known) == "lightning", s)
check("the spells the character does not know are left out", A.spell_type(golem, wand, A.bits_of({ "fire" })) == "fire")
local rend_wand = { kind = "magic", damage = 0x10, imbued = 0x200 + 0x1, emod = 1.0 }
check("a Fire Rending, Critical Strike wand", near(A.score(golem, rend_wand, { types = 0x10 }), 0.1 * 2.5 * (1 + 0.5 * 0.5 * 1.2)))
-- a creature the catalog does not have: the weapons are still told apart
check("an unknown creature: by the weapon alone", near(A.score(A.wrap(object(2)), wand, { types = known }), 1.15 * 1.03))
-- launchers strike with their ammunition's type
local bow = { kind = "missile", launcher = true, damage = 0x10, imbued = 0, mod = 2.4, bonus = 10 }
skills({ [47] = 300 })
s, i = A.score(golem, bow, {})
check("a fire bow with untyped arrows strikes with fire", i == 5)
s, i = A.score(golem, bow, { ammo = 0x8 })
check("with frost arrows it strikes with cold", i == 4)
s, i = A.score(golem, { kind = "missile", launcher = true, damage = 0, imbued = 0 }, {})
check("a plain bow with untyped arrows pierces", i == 2)
local frost_bow = { kind = "missile", launcher = true, damage = 0x8, imbued = 0, mod = 2.0, bonus = 20 }
it, why = A.pick(A.wrap(object(2)), { cand("Fire Bow", bow), cand("Frost Bow", frost_bow) }, { ammo_top = 30 })
check("launchers: arrow plus elemental bonus, times the modifier", it.name == "Frost Bow" and why:find("116.67", 1, true) ~= nil, why)   -- (30+20)*2.0 = 100 > (30+10)*2.4 = 96, each times the plain criticals' 1.1667
-- facts read off a weapon
local wprops = {
	[500] = { class = "MissileWeapon", wcid = 900893, name = "Lightning Bomb", xi = { [34] = 40 }, xf = { [11] = 0.5, [14] = 1.5 },
		app = { ints = { [45] = 0x40, [158] = 2, [159] = 38, [160] = 360 }, floats = {}, spells = {} } },
	[501] = { class = "MeleeWeapon", wcid = 12345, name = "Sword [AC][BS][Golem]", xi = { [32] = 44, [34] = 50 }, xf = { [11] = 0.4 },
		app = { ints = { [45] = 0x3, [179] = 0x8, [303] = 0x2, [166] = 13 }, floats = { [147] = 0.15, [155] = 0.625 }, spells = {} } },
	[502] = { class = "MissileWeapon", wcid = 23456, name = "Bow", xi = { [17] = 1 }, xf = { [14] = 2.4 }, app = { ints = { [45] = 0x10, [204] = 10 }, floats = {}, spells = {} } },
	[503] = { class = "WandStaffOrb", wcid = 34567, name = "Wand [Fire][CB]", xi = {}, xf = {},
		app = { ints = { [45] = 0x10, [263] = 0x10 }, floats = { [152] = 1.18, [157] = 0.3, [136] = 1.5 }, spells = {} } },
	[504] = { class = "MeleeWeapon", wcid = 45678, name = "Unseen Sword", xi = { [34] = 30 }, xf = { [11] = 0.5 }, held = true },
}
local appraisals = 0
local wmeta = {}
local wmethods = {
	appraisal = function(self) local p = wprops[rawget(self, "id")]; return (not p.held) and p.app or p.got end,
	int = function(self, key) local p = wprops[rawget(self, "id")]; if key >= 0x0D000000 then return p.xi[key - 0x0D000000] end return nil end,
	float = function(self, key) local p = wprops[rawget(self, "id")]; if key >= 0x0A000000 then return p.xf[key - 0x0A000000] end return nil end,
	did = function(self, key) return nil end,
}
wmeta.__index = function(o, k) if wmethods[k] then return wmethods[k] end return wprops[rawget(o, "id")][k] end
local function weapon(id) return setmetatable({ id = id }, wmeta) end
act = { appraise = function(id) appraisals = appraisals + 1; local p = wprops[id]; p.got = p.app or { ints = { [45] = 0x1 }, floats = {}, spells = {} }; return p.got end }
local CATS = { [1612] = 154, [1616] = 154, [2586] = 625, [3250] = 700 }   -- Blood Drinker II and VI, Major Blood Thirst, Major Spirit Thirst
magic = { spell = function(id) return { level = 6, category = CATS[id] } end }
game.player.enchantments = {}
run(function()
	local f = A.facts(weapon(500))
	check("facts: a bomb", f.kind == "missile" and f.bomb == true and f.launcher == nil and f.damage == 0x40 and f.wield == 360 and f.top == 40 and f.var == 0.5 and f.mod == 1.5, f.top)
	f = A.facts(weapon(501))
	check("facts: a sword's rolls, imbues (every slot) and slayer", f.kind == "melee" and f.imbued == 0xA and f.crit == 0.15 and f.cleave == 0.625 and f.slayer == 13
		and f.slayerx == 1.3 and f.skill == 44 and f.top == 50, f.imbued)
	f = A.facts(weapon(502))
	check("facts: a launcher", f.kind == "missile" and f.launcher == true and f.bomb == nil and f.mod == 2.4 and f.bonus == 10 and f.top == nil)
	f = A.facts(weapon(503))
	check("facts: a caster's element, cleave and criticals", f.kind == "magic" and f.emod == 1.18 and f.rtype == 0x10 and f.rmod == 0.3 and f.critx == 1.5)
	check("each weapon is appraised once, anew", appraisals == 4, appraisals)
	f = A.facts(weapon(504))
	check("and kept after", appraisals == 5 and f.damage == 0x1 and A.facts(weapon(504)) == f and appraisals == 5, appraisals)
	-- a weapon appraised while wielded shows its damage with the buffs on its wielder: taken off again
	wprops[506] = { class = "MeleeWeapon", wcid = 2, name = "Buffed Sword", wielder = 7, xi = { [34] = 58 }, xf = { [11] = 0.4 },
		app = { ints = { [45] = 0x1 }, floats = {}, spells = { 1612, 2586, 0x80000000 + 1616 } } }
	game.player.enchantments = { { spell = 1612, category = 154 }, { spell = 2586, category = 625 } }   -- the sword's own, on its wielder
	frame_time = frame_time + 4
	f = A.facts(weapon(506))
	check("a wielded weapon's own damage: the buffs on its wielder taken off", f.top == 50 and f.own.d[154] == 4 and f.own.d[625] == 4, f.top)
	game.player.enchantments = {}
	frame_time = frame_time + 4
end)
-- buffs: a weapon's own spells and the character's own
local W = dofile("test_weak.lua")
check("cantrips by level: Minor, Major, Epic, Legendary Blood Thirst", W.buff.d[2598] == 2 and W.buff.d[2586] == 4 and W.buff.d[4661] == 7 and W.buff.d[6089] == 10
	and W.buff.e[3251] == 0.01 and W.buff.e[3250] == 0.03 and W.buff.e[4670] == 0.05 and W.buff.e[6098] == 0.07)
skills({ [44] = 300 })
local function sword(own) return { kind = "melee", damage = 0x2, imbued = 0, var = 0.4, skill = 44, top = 50, own = { d = own, e = {}, m = {} } } end
local drinker, thirsty = sword({ [154] = 4 }), sword({ [154] = 4, [625] = 4 })
it, why = A.pick(golem, { cand("Sword of Blood Drinker II", drinker), cand("Sword of Blood Drinker II and Major Blood Thirst", thirsty) })
local each = 0.5 * (K / (70 + K)) * sword_var * 0.8
check("of two equal swords, the one with Major Blood Thirst too", it.name:find("Thirst") ~= nil and why:find(string.format("%.2f", 58 * each), 1, true) ~= nil, why)
it = A.pick(golem, { cand("Sword of Blood Drinker II", drinker, true), cand("Sword of Blood Drinker II and Major Blood Thirst", thirsty) })
check("under a tenth better: the one in hand stays for now", it.name == "Sword of Blood Drinker II")
props[4].wcid = 27254; props[5].wcid = 27254
it = A.pick(A.wrap(object(4)), { cand("Sword of Blood Drinker II", drinker, true), cand("Sword of Blood Drinker II and Major Blood Thirst", thirsty) })
check("still on the second monster", it.name == "Sword of Blood Drinker II")
it, why = A.pick(A.wrap(object(5)), { cand("Sword of Blood Drinker II", drinker, true), cand("Sword of Blood Drinker II and Major Blood Thirst", thirsty) })
check("the better one on three monsters running is taken up", it.name:find("Thirst") ~= nil and why:find("three monsters running") ~= nil, why)
game.player.enchantments = { { spell = 1616, category = 154, remaining = 600 } }   -- the character's own Blood Drinker VI
frame_time = frame_time + 4
local six = sword({ [154] = 20 })
it, why = A.pick(golem, { cand("Sword of Blood Drinker VI", six), cand("Sword of Blood Drinker II and Major Blood Thirst", thirsty) })
local _, why_six = A.pick(golem, { cand("Sword of Blood Drinker VI", six) })
check("under the character's own Blood Drinker VI the weapon's own adds nothing; the cantrip still does",
	it.name:find("Thirst") ~= nil and why:find(string.format("%.2f", 74 * each), 1, true) ~= nil and why_six:find(string.format("%.2f", 70 * each), 1, true) ~= nil, why .. " / " .. why_six)
game.player.enchantments = {}
frame_time = frame_time + 4
it = A.pick(golem, { cand("Sword of Blood Drinker VI", six), cand("Sword of Blood Drinker II and Major Blood Thirst", thirsty) })
check("without it, Blood Drinker VI beats II and a Major cantrip", it.name == "Sword of Blood Drinker VI")
-- casters: Spirit Thirst adds to the caster's elemental bonus
skills({ [34] = 360 })
local plain_wand = { kind = "magic", damage = 0x40, imbued = 0, emod = 1.10, own = { d = {}, e = {}, m = {} } }
local thirst_wand = { kind = "magic", damage = 0x40, imbued = 0, emod = 1.10, own = { d = {}, e = { [700] = 0.03 }, m = {} } }
check("a wand's Major Spirit Thirst adds 3% for its own element", near(A.score(golem, thirst_wand, { types = known }), 1.13 * 1.03)
	and near(A.score(golem, plain_wand, { types = known }), 1.10 * 1.03))
check("and nothing for another element", near(A.score(golem, thirst_wand, { types = 0x20 }), 1.03))
it = A.pick(golem, { cand("Wand", plain_wand), cand("Wand of Major Spirit Thirst", thirst_wand) }, { types = known })
check("the wand with Spirit Thirst is chosen", it.name == "Wand of Major Spirit Thirst")
-- launchers: Blood Drinker is added to the arrow before the modifier
skills({ [47] = 300 })
local bd_bow = { kind = "missile", launcher = true, damage = 0x10, imbued = 0, mod = 2.4, bonus = 10, own = { d = { [154] = 4 }, e = {}, m = {} } }
it, why = A.pick(A.wrap(object(2)), { cand("Fire Bow", bow), cand("Fire Bow of Blood Drinker II", bd_bow) }, { ammo_top = 30, ammo_var = 0.4 })
check("a bow: arrow, elemental bonus and Blood Drinker, times the modifier", it.name:find("Drinker") ~= nil
	and why:find(string.format("%.2f", (30 + 10 + 4) * 2.4 * 0.8 * (0.9 + 0.1 * 2 / 0.75)), 1, true) ~= nil, why)
local unseen = A.facts(setmetatable({ id = 505 }, { __index = function(o, k) if k == "appraisal" then return function() return nil end end if k == "int" or k == "float" or k == "did" then return function() return nil end end return ({ class = "MeleeWeapon", wcid = 1 })[k] end }))
check("outside a task nothing is asked, and nothing kept", appraisals == 6 and unseen.damage == 0, appraisals)

-- 7c2. one build for every server: the standard catalog everywhere, a server's own where the world's name begins
-- with its name
local no_armor = { kind = "melee", damage = 0x2, imbued = 0x80000000, var = 0.4, skill = 44 }
skills({ [44] = 300 })
local wname, own_name = A.world()
check("the world is known by its name, and its catalog by how the name begins", wname == "Project ACX Preview" and own_name == "Project ACX")
check("Project ACX: an ignore-all-armor weapon leaves 15% of the armor", A.rules().ignore_all_armor == 0.15
	and near(A.score(golem, no_armor), 0.5 * (K / (70 * 0.15 + K)) * sword_var))
props[6].wcid = 900001
local custom = A.wrap(object(6))
local cc = A.creature(custom)
check("a creature of the server's own is known there", cc ~= nil and cc.res[5] == 2 and cc.arm[1] == 100 and cc.kind == 77, cc and cc.kind)
check("and the standard creatures as well", A.creature(golem) ~= nil and A.creature(golem).kind == 13)
wprops[507] = { class = "MeleeWeapon", wcid = 777, name = "Server Sword", xi = { [34] = 30 }, xf = { [11] = 0.5 },
	app = { ints = { [45] = 0x1, [166] = 13 }, floats = {}, spells = { 99001, 2586 } } }
run(function()
	local f = A.facts(weapon(507))
	check("a server's own spell and slayer figures are used beside the standard ones", f.own.d[99001] == 5 and f.own.d[625] == 4 and f.slayerx == 2, f.slayerx)
end)
world_name = "Some Other Server"; frame_time = frame_time + 11
wname, own_name = A.world()
check("another server: the standard catalog and stock rules", wname == "Some Other Server" and own_name == nil and A.rules().bombs == nil
	and A.rules().armor_cleave_as_is == false and A.creature(golem) ~= nil and A.creature(custom) == nil)
check("stock ACE: armor is ignored outright", near(A.score(golem, no_armor), 0.5 * sword_var))
run(function()
	local f = A.facts(weapon(500))
	check("stock ACE: a weenie in Project ACX's bomb range is a plain thrown weapon", f.bomb == nil and f.kind == "missile" and f.top == 40)
	f = A.facts(weapon(501))
	check("stock ACE: armor cleaving goes by the weapon's spell level, not its value", near(f.cleave, 0.9), f.cleave)
end)
world_name = nil; frame_time = frame_time + 11
check("before a world is entered: the standard catalog and stock rules", A.rules().bombs == nil and A.creature(golem) ~= nil)
world_name = "Project ACX"; frame_time = frame_time + 11
run(function()
	local f = A.facts(weapon(500))
	check("back on Project ACX the weapons are read anew, by its rules", f.bomb == true and A.rules().bombs ~= nil)
end)

-- 7d. the generated catalog, whatever server it was made from: its shape, not its figures
local function well_formed(cat)
	local bad, creatures = 0, 0
	for _, n in pairs(cat.c) do
		creatures = creatures + 1
		local p = cat.p[n]
		if type(p) ~= "string" or #p < 57 or p:find("%D") ~= nil then bad = bad + 1 end
	end
	return cat.v == 2 and bad == 0 and type(cat.buff) == "table" and type(cat.buff.d) == "table" and type(cat.slayer) == "table", creatures
end
local real = dofile("acxweak.lua")
local fine, creatures = well_formed(real)
check("the standard catalog is well formed", fine and creatures > 1000, creatures .. " creatures")
local listed = 0
for _, name in ipairs(dofile("acxservers.lua")) do
	local cat = dofile(name .. ".lua")
	listed = listed + 1
	check("a server's own catalog is well formed: " .. name, (well_formed(cat)) and type(cat.world) == "string" and cat.world ~= "" and type(cat.rules) == "table")
end

-- 8. the report
frame_time = frame_time + 20; A.tick()
check("the report is written", saved ~= nil and saved.name == "tank-acx-Tester.txt" and saved.text:find("ticks") ~= nil)
print(saved and saved.text or "")
print(fails == 0 and "ALL PASSED" or (fails .. " FAILED"))
os.exit(fails == 0 and 0 or 1)
