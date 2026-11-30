-- A server's own catalog for test_acx.lua, in the form gen_weak.py --world-name writes: Project ACX's rules, and one
-- creature the standard catalog (test_weak.lua) does not have (900001: weak to fire, armored, creature type 77).
return {
v=2,
world="Project ACX",
rules={armor_cleave_as_is=true,ignore_all_armor=0.15,loot_slayer=1.3,bombs={first=900890,last=900897,skill=38,tier=30004},},
imperil=75,
slayer={[777]=2},
buff={d={[99001]=5},e={},m={}},
p={"0500500500502000500500500100010001000100010001000100010077"},
c={[900001]=1},
}
