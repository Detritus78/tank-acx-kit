-- A small fixed catalog for test_acx.lua, in acxweak.lua's form: the tests check the layer's arithmetic against these
-- figures, so they give the same answer whatever the server's creature data is. (Taken from Project ACX's data
-- on 2026-11-30: an Olthoi Needler, 24959, and a Copper Golem Kingpin, 27254; the spells are the game's own; the
-- rules are Project ACX's, and test_acx.lua also runs the layer with stock ACE's.)
return {
v=2,
rules={armor_cleave_as_is=true,ignore_all_armor=0.15,loot_slayer=1.3,bombs={first=900890,last=900897,skill=38,tier=30004},},
imperil=75,
slayer={},
buff={d={[1612]=4,[1616]=20,[2586]=4,[2598]=2,[4661]=7,[6089]=10},e={[3250]=0.03,[3251]=0.01,[4670]=0.05,[6098]=0.07},m={}},
p={"070100075060055025045100016701670184016701840251020901671","0330500830200101001001000060007000900050004400300060010013"},
c={[24959]=1,[27254]=2},
}
