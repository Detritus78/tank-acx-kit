#!/usr/bin/env python3
"""Build the patched Tank from a pristine copy of Dereth's Tank and install it.

    patch_tank.py --src DIR [--dest DIR] [--check]

--src    a pristine Tank folder, as Dereth ships it (may be left out when exactly one upstream-* folder lies beside
         this script)
--dest   where Pyreal loads Tank from (default: ~/.config/pyreal/plugins/tank); any other folder to build into
--check  build and verify only; install nothing

Needs Python 3 and Lua 5.4 (`lua` and `luac` on the PATH: every patched file is syntax-checked and the layer's tests
are run before anything is installed).

Always starts from the pristine copy, so running it again changes nothing, and a new Tank version is one
download and one run. Every change is mechanical and counted; a count of zero stops the build (the code this
expects has moved). What the changes are for is in acx.lua's header. The player's own files in --dest (routes,
profiles, metas that the pristine copy doesn't have) are kept.
"""
import argparse, os, re, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))

# (pattern, replacement, least number of places expected over all files)
REWRITES = [
    (r'game\.inventory\.items\(\)', '__acx.items()', 20),
    (r'(?<![\w.:])ipairs\(', '__acx.ipairs(', 150),
    (r'game\.world:find\(', '__acx.find(', 8),
    (r'(?<![\w.:])pawait\(', '__acx.pawait(', 50),
    (r'(?<![\w.:])await\(', '__acx.await(', 0),
    (r'(?<![\w.:])task\.sleep\(', '__acx.sleep(', 20),
]

HEADER = '__acx = __acx or require("acx")   -- ACX: the time-budget layer every call below goes through (acx.lua)\n'

# Applied to the pristine text, before the rewrites: (what, old, new)
ENGINE_PRE = [
    ('facts_of',
     '''local function facts_of(w)
	local f = weapon_facts[w.id]
	if f == nil then
		local dt, im = w:int(DAMAGE_TYPE), w:int(IMBUED)
		if dt == nil and im == nil then
			local ok, a = pawait(act.appraise(w.id))
			local ints = ok and a and a.ints or {}
			dt, im = ints[DAMAGE_TYPE], ints[IMBUED]
		end
		f = { damage = dt or 0, imbued = im or 0 }
		weapon_facts[w.id] = f
	end
	return f
end
''',
     '''local function facts_of(w)
	-- ACX: everything of the weapon that decides its hit (its damage, loot rolls, imbues in every slot, slayer), read
	-- and kept by acx.lua (M.facts). Dereth's read its damage type and its first imbue slot.
	return __acx.facts(w)
end
'''),
    ('choose_weapon',
     '''function E.choose_weapon(o, row)
	local named = S.list("Weapons")
	local best, best_score = nil, -1
	local vul = vulned(o)
	for _, it in ipairs(game.inventory.items()) do
		if (#named == 0 or S.listed("Weapons", it.name))
			and (it.class == "MeleeWeapon" or (it.class == "MissileWeapon" and not is_ammo(it) and not is_grenade(it))) then
			local f = facts_of(it)
			local t = row.damage
			local score = 0
			if DAMAGE_BITS[t] ~= nil and bit32.band(f.damage, DAMAGE_BITS[t]) ~= 0 then
				score = score + 2
			end
			if REND_BITS[t] ~= nil and bit32.band(f.imbued, REND_BITS[t]) ~= 0 then
				score = score + (vul and 1 or 3)
			end
			if bit32.band(f.imbued, STRIKES) ~= 0 then
				score = score + (vul and 4 or 1)
			end
			if score > best_score then
				best, best_score = it, score
			end
		end
	end
	return best
end
''',
     '''-- ACX: the vulnerabilities the macro has on monster `o` now, as { [damage type bit] = multiplier } (by the level
-- of the vulnerability it casts: I to VIII are x1.1, 1.25, 1.5, 1.75, 2.0, 2.5, 2.85, 3.1), or nil. A rend or a cleave
-- of that type adds nothing while one is on.
function E.acx_vulns(o)
	local on = o ~= nil and debuffed[o.id] or nil
	if on == nil then
		return nil
	end
	local out = nil
	for kind, fam in pairs(spells.VULNS) do
		local v = on[fam]
		if v ~= nil and v.at ~= nil and (v.lasts == nil or os.clock() < v.at + v.lasts) then
			local s = spells.best(fam, S.get("MaxSpellLevel"), S.get("SpellDiffExcessThreshold-Hunt"))
			out = out or {}
			out[DAMAGE_BITS[kind]] = ({ 1.1, 1.25, 1.5, 1.75, 2.0, 2.5, 2.85, 3.1 })[s and s.level or 6] or 2.5
		end
	end
	return out
end

-- ACX: the ammunition the macro shoots (the Ammo setting's, else what is readied, else the first in the pack): its
-- damage type bits, highest damage and variance, looked up every ten seconds.
function E.acx_ammo()
	local kept, t = E.acx_ammo_kept, os.clock()
	if kept ~= nil and t >= kept.at and t - kept.at < 10 then
		return kept.bits, kept.top, kept.var
	end
	local me = game.player.id
	local want = string.lower(S.get("Ammo") or "")
	local found = nil
	for _, it in ipairs(game.inventory.items()) do
		if is_ammo(it) and (want == "" or string.lower(it.name or "") == want) and (found == nil or it.wielder == me) then
			found = it
		end
	end
	local f = found ~= nil and __acx.facts(found) or nil
	E.acx_ammo_kept = { at = os.clock(), bits = f and f.damage or nil, top = f and f.top or nil, var = f and f.var or nil }
	return E.acx_ammo_kept.bits, E.acx_ammo_kept.top, E.acx_ammo_kept.var
end

-- ACX: every weapon is scored by the hit the server would deal with it on this monster, by the server's own rules
-- (acx.lua, "Weapons"): the monster's resistance and armor from the catalog, the weapon's damage, its loot rolls
-- ([AC], [BS], [CB], a slayer), its imbues at the character's base skill, a bomb's own vulnerability, and what its
-- own spells and the character's buffs add (Blood Drinker and Blood Thirst; a caster's Spirit Drinker and Spirit
-- Thirst; a launcher's modifier). A row that names
-- a damage type keeps to the weapons that strike with it. Casters are chosen among when the Weapons list names
-- nothing else. Dereth's gave points for the row's damage type and for imbues, so with Damage `auto` it could not
-- tell one weapon from another.
function E.choose_weapon(o, row)
	local named = S.list("Weapons")
	local me = game.player.id
	local list, casters, launcher = {}, {}, false
	for _, it in ipairs(game.inventory.items()) do
		if #named == 0 or S.listed("Weapons", it.name) then
			if it.class == "MeleeWeapon" or (it.class == "MissileWeapon" and not is_ammo(it) and not is_grenade(it)) then
				local f = facts_of(it)
				launcher = launcher or f.launcher == true
				table.insert(list, { item = it, f = f, held = it.wielder == me })
			elseif it.class == "WandStaffOrb" and #named > 0 then
				table.insert(casters, it)
			end
		end
	end
	local ctx = { only = DAMAGE_BITS[row.damage], on = E.acx_vulns(o) }
	if #list == 0 then
		for _, it in ipairs(casters) do
			table.insert(list, { item = it, f = facts_of(it), held = it.wielder == me })
		end
		if #list > 0 then
			ctx.types = __acx.bits_of(known_types())
		end
	elseif launcher then
		ctx.ammo, ctx.ammo_top, ctx.ammo_var = E.acx_ammo()
	end
	local best, why = __acx.pick(o, list, ctx)
	-- Said once a monster and weapon, when the weapon is to be changed: the log shows what was weighed.
	if best ~= nil and o ~= nil and best.wielder ~= me then
		local key = tostring(o.id) .. ":" .. tostring(best.id)
		if E.acx_said ~= key then
			E.acx_said = key
			E.note("%s: %s", tostring(o.name), tostring(why))
		end
	end
	return best
end
'''),
    ('auto spell element',
     '''-- Whether the pack holds a caster of that name.
local function caster_named(name)
''',
     '''-- ACX: with Damage `auto`, the element a monster fought with a caster is cast at: the one the server would deal the
-- most with, of those the character has an attack spell of (the monster's resistance from the catalog, the caster's
-- element, cleave, rend and criticals). Dereth's took the first element of a fixed list that the character knows.
-- Nil for a monster fought with a weapon, and then that list stands. Kept five seconds a monster.
function E.acx_spell_type(o, row)
	if o == nil then
		return nil
	end
	local t = os.clock()
	local kept = E.acx_cast ~= nil and E.acx_cast[o.id] or nil
	if kept ~= nil and t >= kept.at and t - kept.at < 5 then
		return kept.kind or nil
	end
	local name, w = weapon_for(o, row), nil
	if name ~= nil and name ~= "" then
		for _, it in ipairs(game.inventory.items()) do
			if w == nil and string.lower(it.name or "") == string.lower(name) then
				w = it
			end
		end
	else
		w = wielded_weapon()
	end
	local kind = nil
	if w ~= nil and w.class == "WandStaffOrb" then
		kind = __acx.spell_type(o, facts_of(w), __acx.bits_of(known_types()), E.acx_vulns(o))
		if kind ~= nil and (kept == nil or kept.kind ~= kind) then
			E.logk("CastInfo", "%s: %s, its weakest to %s", tostring(o.name), kind, tostring(w.name))
		end
	end
	if E.acx_cast == nil or (E.acx_cast_n or 0) > 200 then
		E.acx_cast, E.acx_cast_n = {}, 0
	end
	E.acx_cast_n = E.acx_cast_n + 1
	E.acx_cast[o.id] = { at = os.clock(), kind = kind or false }
	return kind
end

-- Whether the pack holds a caster of that name.
local function caster_named(name)
'''),
    ('damage_of auto',
     '''			if spells.best(f, S.get("MaxSpellLevel"), S.get("SpellDiffExcessThreshold-Hunt")) ~= nil then
				return "drain"
			end
		end
	end
	return d
end
''',
     '''			if spells.best(f, S.get("MaxSpellLevel"), S.get("SpellDiffExcessThreshold-Hunt")) ~= nil then
				return "drain"
			end
		end
	end
	-- ACX: `auto` for a monster fought with a caster is the element it is weakest to (E.acx_spell_type).
	if d == "auto" and o ~= nil and E.acx_spell_type ~= nil then
		return E.acx_spell_type(o, row) or d
	end
	return d
end
'''),
    ('shield from the list',
     '''-- The shields and offhand weapons found missing, so each is said once.
local offhand_missing = {}
''',
     '''-- ACX: the shield the Items page's weapons name, if the pack holds it (VTank takes up the shield in its item list
-- beside a one-handed weapon; here an Offhand had to be named by hand).
function E.acx_listed_shield()
\tif #S.list("Weapons") == 0 then
\t\treturn nil
\tend
\tfor _, it in ipairs(game.inventory.items()) do
\t\tif it.class == "Armor" and S.listed("Weapons", it.name) then
\t\t\treturn it.name
\t\tend
\tend
\treturn nil
end

-- The shields and offhand weapons found missing, so each is said once.
local offhand_missing = {}
'''),
    ('ready_offhand name',
     '''\tlocal name = row.offhand
\tif name == nil or name == "" then
\t\tname = S.get("Offhand")
\tend
\tif name == nil or name == "" then
\t\treturn
\tend
''',
     '''\tif os.clock() < (E.acx_offhand_wait or 0) then
\t\treturn   -- ACX: the last try was refused; not asked again for a minute
\tend
\tlocal name = row.offhand
\tif name == nil or name == "" then
\t\tname = S.get("Offhand")
\tend
\tif name == nil or name == "" then
\t\tname = E.acx_listed_shield()   -- ACX: with no Offhand named, the shield among the Items page's weapons
\tend
\tif name == nil or name == "" then
\t\treturn
\tend
'''),
    ('ready_offhand refusal',
     '''\tE.note(ok and "taking up %s beside the weapon" or "could not take up %s: %s", item.name, tostring(why))
''',
     '''\tE.note(ok and "taking up %s beside the weapon" or "could not take up %s: %s", item.name, tostring(why))
\tif not ok then
\t\tE.acx_offhand_wait = os.clock() + 60
\tend
'''),
    ('offhand beside a thrown weapon',
     '''\tif weapon ~= nil and weapon.class == "MeleeWeapon" then
\t\tready_offhand(row)
\tend
''',
     '''\t-- ACX: a thrown weapon leaves the other hand free for the shield too. Thrown = a missile weapon that takes no
\t-- ammunition (the public AmmoType, 0x0D000011, is unset; a bow, crossbow or atlatl names its ammunition, and the
\t-- server refuses a shield beside those). ACX's bombs don't stack, so a stack is no test.
\tif weapon ~= nil and (weapon.class == "MeleeWeapon"
\t\tor (weapon.class == "MissileWeapon" and not is_ammo(weapon) and (weapon:int(0x0D000011) or 0) == 0)) then
\t\tready_offhand(row)
\tend
'''),
    ('gap between two places',
     '''function E.object_created(id)
''',
     '''-- ACX: metres between two places of one landblock neighbourhood (`{ cell, x, y, z }`), or nil when either is unknown.
function E.acx_gap(a, b)
	if type(a) ~= "table" or type(b) ~= "table" or a.cell == nil or b.cell == nil or a.x == nil or b.x == nil
		or a.y == nil or b.y == nil then
		return nil
	end
	local ax = bit32.rshift(a.cell, 24) * 192 + a.x
	local ay = bit32.band(bit32.rshift(a.cell, 16), 0xFF) * 192 + a.y
	local bx = bit32.rshift(b.cell, 24) * 192 + b.x
	local by = bit32.band(bit32.rshift(b.cell, 16), 0xFF) * 192 + b.y
	local dz = (a.z or 0) - (b.z or 0)
	return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2 + dz * dz)
end

function E.object_created(id)
'''),
    ('corpse matched to its own monster',
     '''	-- The corpse can come before the monster leaves.
	for mid, a in pairs(attacked) do
		if name == "Corpse of " .. a.name and os.clock() - a.at < 20 then
			attacked[mid] = nil
			-- Dead, though its body has not left yet: not a target any more.
			ignored[mid] = os.clock() + 3600
			dead_ids[mid] = true
			if E.target ~= nil and E.target.id == mid then
				E.target = nil
			end
			kill(a.name)
			return
		end
	end
end
''',
     '''	-- The corpse can come before the monster leaves.
	-- ACX: of the monsters of that name fought lately, the one whose body lies where the corpse is. Dereth's took the
	-- first of that name it came to, so with two of a kind in a fight the living one could be marked dead and left
	-- alone for an hour while it attacked.
	local pick, pick_gap, twins = nil, nil, 0
	for mid, a in pairs(attacked) do
		if name == "Corpse of " .. a.name and os.clock() - a.at < 20 then
			twins = twins + 1
			local m = game.world:get(mid)
			local gap = E.acx_gap(o.position, m and m.position or a.place)
			if pick == nil or (gap ~= nil and (pick_gap == nil or gap < pick_gap))
				or (gap == nil and pick_gap == nil and E.target ~= nil and E.target.id == mid) then
				pick, pick_gap = mid, gap
			end
		end
	end
	-- A corpse metres from every one of them is not theirs (another's kill, or a monster this macro never fought).
	if twins > 1 then
		-- said, so the log shows each time this choice was made
		E.note("%s: %d of that name in the fight; the one %s from the corpse is the dead one, the rest fight on", name,
			twins, pick_gap and string.format("%.1f m", pick_gap) or "(place unknown)")
	end
	if pick ~= nil and (pick_gap == nil or pick_gap <= 2) then
		local a = attacked[pick]
		attacked[pick] = nil
		-- Dead, though its body has not left yet: not a target any more.
		ignored[pick] = os.clock() + 3600
		dead_ids[pick] = true
		if E.target ~= nil and E.target.id == pick then
			E.target = nil
		end
		kill(a.name)
	end
end
'''),
    ('player steering is not the monster\'s fault',
     '''		if not ok and why ~= "walking" and why ~= "stopped" and why ~= "target_gone" and why ~= "interrupted" then
			if why == "stuck" then
				unstick()
			end
			blacklist(target.id, target.name, "cannot reach it: " .. tostring(why))
		end
		return
''',
     '''		-- ACX: `player_moving` is the player steering the character, which says nothing of the monster: the walk is
		-- tried again in a moment. Dereth's left the monster alone for 30 s (doubling), and after two of those it
		-- was not fought even from right beside the character.
		if not ok and why == "player_moving" then
			task.sleep(400)
			return
		end
		if not ok and why ~= "walking" and why ~= "stopped" and why ~= "target_gone" and why ~= "interrupted" then
			if why == "stuck" then
				unstick()
			end
			blacklist(target.id, target.name, "cannot reach it: " .. tostring(why))
		end
		return
'''),
    ('weapon_for',
     '''local function weapon_for(target, row)
\tlocal name = row.weapon
''',
     '''local function weapon_for(target, row)
\tlocal name = row.weapon
\t-- ACX: a row with no weapon of its own chooses among the Items page's weapons when it lists any, as VTank's
\t-- default row does. With none listed, the Weapon setting is used, as before.
\tif (name == nil or name == "") and #S.list("Weapons") > 0 then
\t\tname = "auto"
\tend
'''),
]

# The same for buffs.lua: the armor's banes and Impenetrability, cast once. On ACEmulator one of these cast on yourself
# lands on every piece of armor and clothing and the shield you wear that can be enchanted (ACE.Server,
# WorldObject_Magic.cs, TryCastItemEnchantment_WithRedirects). Stock Tank casts each on every piece in turn (eight
# spells on nine pieces is 72 casts); here each is cast once on the character and noted for every piece. Should a cast
# on the character be refused, or show on no piece three times running, the armor is buffed piece by piece, as stock
# Tank does, for half an hour.
BUFFS_PRE = [
    ('next_item: one cast for all the armor',
     '''			local w = fams and check(it, fams)
			if w ~= nil then
				return w
			end
''',
     '''			local w = fams and check(it, fams)
			if w ~= nil then
				if fams == B.ARMOR and os.clock() >= (B.acx_piecewise or 0) then
					-- ACX: cast once on the character, for every armor piece worn
					w.self_all = true
					w.armor = {}
					for _, a in ipairs(game.inventory.items()) do
						if a.wielder == me and a.class == "Armor" and not S.listed("NoBuffItems", a.name) then
							table.insert(w.armor, a)
						end
					end
				end
				return w
			end
'''),
    ('confirmed: shown by any piece',
     '''		local lv = cat and item_levels(st.item)[cat]
''',
     '''		if st.self_all then
			-- ACX: cast on the character, it shows on any piece that took it (looked for twice a second)
			if st.looked ~= nil and os.clock() - st.looked < 0.5 then
				return false
			end
			for _, a in ipairs(st.armor) do
				local l = cat and item_levels(a)[cat]
				if l ~= nil and l >= (st.spell.level or 0) then
					return true
				end
			end
			st.looked = os.clock()
			return false
		end
		local lv = cat and item_levels(st.item)[cat]
'''),
    ('label',
     '''	return st.spell.name .. (st.item and (" on " .. st.item.name) or "")
''',
     '''	return st.spell.name .. (st.self_all and " on all your armor" or st.item and (" on " .. st.item.name) or "")
'''),
    ('carry_on: noted for every piece',
     '''			log[st.key] = item_entry(spells.duration(st.spell.id))
			store.character.tank_item_buffs = log
		end
		if B.force ~= nil then
			B.force.done[st.key] = true
			B.force.cast = B.force.cast + 1
		end
''',
     '''			log[st.key] = item_entry(spells.duration(st.spell.id))
			-- ACX: the one cast covered every armor piece
			for _, a in ipairs(st.armor or {}) do
				log[tostring(a.id) .. ":" .. st.family] = item_entry(spells.duration(st.spell.id))
			end
			store.character.tank_item_buffs = log
		end
		if B.force ~= nil then
			B.force.done[st.key] = true
			for _, a in ipairs(st.armor or {}) do
				B.force.done[tostring(a.id) .. ":" .. st.family] = true
			end
			B.force.cast = B.force.cast + 1
		end
'''),
    ('carry_on: shown on no piece',
     '''		B.note("buff: %s: no effect showed; casting it again", label(st))
''',
     '''		if st.self_all then
			-- ACX: cast on the character three times and on no piece: the armor is buffed piece by piece for a while
			st.no_show = (st.no_show or 0) + 1
			if st.no_show >= 3 then
				B.note("buff: %s: it showed on no piece; armor is buffed piece by piece for half an hour", label(st))
				B.acx_piecewise = os.clock() + 1800
				B.step = nil
				return nil
			end
		end
		B.note("buff: %s: no effect showed; casting it again", label(st))
'''),
    ('carry_on: skipped for every piece',
     '''		skipped[st.key] = os.clock() + 300
''',
     '''		skipped[st.key] = os.clock() + 300
		for _, a in ipairs(st.armor or {}) do
			skipped[tostring(a.id) .. ":" .. st.family] = skipped[st.key]
		end
'''),
    ('cast: on the character',
     '''	local target = w.item and w.item.id or nil
''',
     '''	local target = w.item and w.item.id or nil
	if w.self_all then
		target = game.player.id   -- ACX: the server puts it on every piece worn
	end
'''),
    ('cast: each piece asked until one shows it',
     '''		if w.item ~= nil then
			-- The item's appraisal shows its enchantments.
			act.appraise(w.item.id)
		end
''',
     '''		if w.self_all then
			-- ACX: the pieces are asked in turn until one shows it (a piece that cannot be enchanted never will)
			for _, a in ipairs(w.armor) do
				pawait(act.appraise(a.id))
				w.looked = nil
				if confirmed(w) then
					break
				end
			end
		elseif w.item ~= nil then
			-- The item's appraisal shows its enchantments.
			act.appraise(w.item.id)
		end
'''),
    ('cast: refused by the server',
     '''		skipped[w.key] = os.clock() + 600
''',
     '''		if w.self_all and (code == 0x03FF or code == 0x0403) then
			-- ACX: not taken cast on the character: the armor is buffed piece by piece for a while
			B.acx_piecewise = os.clock() + 1800
			B.step = nil
			return false, string.format("%s: not taken cast on yourself (%s); armor is buffed piece by piece for half an hour",
				label(w), tostring(why))
		end
		skipped[w.key] = os.clock() + 600
		for _, a in ipairs(w.armor or {}) do
			skipped[tostring(a.id) .. ":" .. w.family] = skipped[w.key]
		end
'''),
    ('cast: refused by the client',
     '''		skipped[w.key] = os.clock() + 120
''',
     '''		if w.self_all then
			-- ACX: the client will not cast it on the character: the armor is buffed piece by piece for a while
			B.acx_piecewise = os.clock() + 1800
			B.step = nil
			return false, string.format("%s: the client will not cast it on yourself (%s); armor is buffed piece by piece for half an hour",
				label(w), tostring(why))
		end
		skipped[w.key] = os.clock() + 120
'''),
]

ENGINE_TICK_OLD = '\t\t\tlocal ok, err = xpcall(tick, where)\n'
ENGINE_TICK_NEW = '\t\t\t__acx.tick()   -- ACX: a tick begins; nothing kept from the last\n' + ENGINE_TICK_OLD

ENGINE_ERR_OLD = '''\t\t\tif not ok then
\t\t\t\tE.note("error: %s", tostring(err))
'''
ENGINE_ERR_NEW = ENGINE_ERR_OLD + '''\t\t\t\t-- ACX: errors also kept whole in the data folder (tank-errors.txt, the last 200)
\t\t\t\tpcall(function()
\t\t\t\t\tE.err_lines = E.err_lines or {}
\t\t\t\t\ttable.insert(E.err_lines, string.format("%s %s %s", os.date("%Y-%m-%d %H:%M:%S"),
\t\t\t\t\t\ttostring(game.player.name), tostring(err)))
\t\t\t\t\twhile #E.err_lines > 200 do table.remove(E.err_lines, 1) end
\t\t\t\t\tfiles.save_data("tank-errors-" .. string.gsub(tostring(game.player.name), "[^%w]", "") .. ".txt",
\t\t\t\t\t\ttable.concat(E.err_lines, "\\n") .. "\\n")
\t\t\t\tend)
'''

SETTINGS_OLD = '''function S.list(name)
\tlocal out = {}
\tfor part in string.gmatch(tostring(S.get(name) or ""), "[^,]+") do
\t\tlocal p = string.match(part, "^%s*(.-)%s*$")
\t\tif p ~= "" then
\t\t\ttable.insert(out, p)
\t\tend
\tend
\treturn out
end

-- Whether a list setting names `value`, without case.
function S.listed(name, value)
\tlocal want = string.lower(tostring(value or ""))
\tfor _, p in __acx.ipairs(S.list(name)) do
\t\tif string.lower(p) == want then
\t\t\treturn true
\t\tend
\tend
\treturn false
end
'''
SETTINGS_NEW = '''-- ACX: a list setting's text is split once and kept until the text changes. Tank asks whether a list names something
-- for every item and every buff family, every tick, and each ask split the text again.
local acx_parsed = {}
local function acx_parse(name)
\tlocal text = tostring(S.get(name) or "")
\tlocal p = acx_parsed[name]
\tif p == nil or p.text ~= text then
\t\tlocal list, set = {}, {}
\t\tfor part in string.gmatch(text, "[^,]+") do
\t\t\tlocal item = string.match(part, "^%s*(.-)%s*$")
\t\t\tif item ~= "" then
\t\t\t\ttable.insert(list, item)
\t\t\t\tset[string.lower(item)] = true
\t\t\tend
\t\tend
\t\tp = { text = text, list = list, set = set }
\t\tacx_parsed[name] = p
\tend
\treturn p
end

function S.list(name)
\tlocal list = acx_parse(name).list
\treturn table.move(list, 1, #list, 1, {})   -- a list of the caller's own: some add to it
end

-- Whether a list setting names `value`, without case.
function S.listed(name, value)
\treturn acx_parse(name).set[string.lower(tostring(value or ""))] == true
end
'''

WINDOW_OLD = '\nreturn W\n'
WINDOW_NEW = '''
-- ACX: a rebuild asked for by a click or an event runs where it cannot pause, and one build of the whole window can
-- outlast an entry's time. Such a rebuild runs as a task, which pauses as its lists are made (acx.lua). The first
-- build, and one asked for inside a task, run where they are called, as before.
do
\tlocal build_now = W.build
\tlocal building, again = false, false
\tfunction W.build(E)
\t\tif W.win == nil or coroutine.isyieldable() then
\t\t\treturn build_now(E)
\t\tend
\t\tif building then
\t\t\tagain = true
\t\t\treturn
\t\tend
\t\tbuilding = true
\t\ttask.spawn(function()
\t\t\tlocal ok, err = pcall(build_now, E)
\t\t\twhile again do
\t\t\t\tagain = false
\t\t\t\tok, err = pcall(build_now, E)
\t\t\tend
\t\t\tbuilding = false
\t\t\tif not ok then
\t\t\t\tprint("window: " .. tostring(err))
\t\t\tend
\t\tend)
\tend
end

return W
'''


def die(msg):
    sys.exit("patch_tank: " + msg)


def once(text, old, new, what):
    if text.count(old) != 1:
        die(f"{what}: expected the code once, found it {text.count(old)} times; Tank has changed there")
    return text.replace(old, new, 1)


def luac_ok(path, text):
    """Syntax check with Lua 5.4's luac. Its 200-locals limit trips on engine.lua's top level (Luau drops constant
    locals, luac doesn't), so the check copy declares top-level functions and plain top-level locals as globals."""
    check = re.sub(r'(?m)^local function ', 'function ', text)
    check = re.sub(r'(?m)^local ([A-Za-z_][\w, ]*)$', r'\1 = nil', check)
    check = re.sub(r'(?m)^local ([A-Za-z_][\w]*(?:, [A-Za-z_][\w]*)*) = ', r'\1 = ', check)
    with tempfile.NamedTemporaryFile('w', suffix='.lua', delete=False) as f:
        f.write(check)
        tmp = f.name
    try:
        r = subprocess.run(['luac', '-p', tmp], capture_output=True, text=True)
        return r.returncode == 0, r.stderr.replace(tmp, os.path.basename(path)).strip()
    finally:
        os.unlink(tmp)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--src')
    ap.add_argument('--dest', default=os.path.expanduser('~/.config/pyreal/plugins/tank'))
    ap.add_argument('--check', action='store_true')
    a = ap.parse_args()
    src = a.src
    if src is None:
        ups = sorted(d for d in os.listdir(HERE) if d.startswith('upstream-') and os.path.isdir(os.path.join(HERE, d)))
        if len(ups) != 1:
            die("pass --src: the pristine Tank folder to build from"
                + (" (several upstream-* folders lie beside the script: " + ', '.join(ups) + ")" if ups else ""))
        src = os.path.join(HERE, ups[0])
    for tool in ('lua', 'luac'):
        if shutil.which(tool) is None:
            die(f"`{tool}` (Lua 5.4) is not on the PATH; it checks the patched files and runs the tests")
    if not os.path.isfile(os.path.join(HERE, 'acxweak.lua')):
        die("no acxweak.lua beside the script (the standard creature catalog, which ships with the kit)")
    if not os.path.isfile(os.path.join(src, 'plugin.toml')):
        die(f"{src} is not a Tank folder")
    for f in os.listdir(src):
        if f.endswith('.lua') and '__acx' in open(os.path.join(src, f)).read():
            die(f"{src}/{f} is already patched; --src must be a pristine copy")

    build = tempfile.mkdtemp(prefix='tank-build-')
    shutil.rmtree(build)
    shutil.copytree(src, build)
    # the layer and its catalogs: the standard one, the list of servers with their own, and those
    ours = ['acx.lua', 'acxweak.lua', 'acxservers.lua'] + sorted(
        f for f in os.listdir(HERE) if re.fullmatch(r'acxweak_[a-z0-9_]+\.lua', f))
    for extra in ours:
        if os.path.isfile(os.path.join(HERE, extra)):
            shutil.copy(os.path.join(HERE, extra), os.path.join(build, extra))
    counts = [0] * len(REWRITES)
    luas = sorted(f for f in os.listdir(build) if f.endswith('.lua') and f not in ours)
    for name in luas:
        p = os.path.join(build, name)
        text = open(p).read()
        if name == 'engine.lua':
            for what, o, n in ENGINE_PRE:
                text = once(text, o, n, 'engine.lua ' + what)
        elif name == 'buffs.lua':
            for what, o, n in BUFFS_PRE:
                text = once(text, o, n, 'buffs.lua ' + what)
        for i, (pat, rep, _) in enumerate(REWRITES):
            text, n = re.subn(pat, rep, text)
            counts[i] += n
        if name == 'engine.lua':
            text = once(text, ENGINE_TICK_OLD, ENGINE_TICK_NEW, 'engine.lua tick loop')
            text = once(text, ENGINE_ERR_OLD, ENGINE_ERR_NEW, 'engine.lua error note')
        elif name == 'settings.lua':
            text = once(text, SETTINGS_OLD, SETTINGS_NEW, 'settings.lua S.list')
        elif name == 'window.lua':
            if not text.endswith(WINDOW_OLD):
                die("window.lua doesn't end with 'return W'")
            text = text[:-len(WINDOW_OLD)] + WINDOW_NEW
        if '__acx' in text:
            text = HEADER + text
        open(p, 'w').write(text)
        ok, err = luac_ok(p, text)
        if not ok:
            die(f"{name} doesn't parse after patching: {err}")
    for (pat, rep, least), n in zip(REWRITES, counts):
        print(f"  {rep:<18} {n:>4} places")
        if n < least:
            die(f"{rep}: only {n} places (expected at least {least}); Tank has changed")
    ok, err = luac_ok('acx.lua', open(os.path.join(build, 'acx.lua')).read())
    if not ok:
        die("acx.lua doesn't parse: " + err)
    r = subprocess.run(['lua', os.path.join(HERE, 'test_acx.lua')], cwd=HERE, capture_output=True, text=True)
    if r.returncode != 0:
        die("acx.lua's tests fail:\n" + r.stdout[-2000:])
    r = subprocess.run(['lua', os.path.join(HERE, 'test_buffs.lua'), os.path.join(build, 'buffs.lua')], cwd=HERE,
                       capture_output=True, text=True)
    if r.returncode != 0:
        die("the tests of the armor's banes fail on the built buffs.lua:\n" + (r.stdout + r.stderr)[-2000:])
    print("  acx.lua and bane tests pass;", len(luas), "Tank files parse")
    version = re.search(r'(?m)^version = "([^"]+)"', open(os.path.join(build, 'plugin.toml')).read()).group(1)
    if a.check:
        print(f"checked Tank {version} from {src}; built in {build}, nothing installed")
        return
    # the player's own files: whatever --dest has under routes/, profiles/, metas/ that the pristine copy lacks
    kept = 0
    for sub in ('routes', 'profiles', 'metas'):
        d = os.path.join(a.dest, sub)
        if os.path.isdir(d):
            os.makedirs(os.path.join(build, sub), exist_ok=True)
            for f in os.listdir(d):
                if not os.path.exists(os.path.join(build, sub, f)):
                    shutil.copy2(os.path.join(d, f), os.path.join(build, sub, f))
                    kept += 1
    old = a.dest + '.old'
    shutil.rmtree(old, ignore_errors=True)
    if os.path.exists(a.dest):
        os.rename(a.dest, old)
    shutil.copytree(build, a.dest)
    shutil.rmtree(old, ignore_errors=True)
    shutil.rmtree(build, ignore_errors=True)
    print(f"installed Tank {version} + ACX layer to {a.dest} ({kept} of your own routes/profiles kept)")


if __name__ == '__main__':
    main()
