#!/usr/bin/env python3
"""Write acxweak.lua: what the server knows of each creature that decides how hard a weapon or spell hits it.

    gen_weak.py [--docker CONTAINER | --host H --port P --user U] [--world ace_world] [--shard ace_shard]
                [--server ace|acx] [--show NAME]

Reads an ACEmulator world database with the `mysql` client: on this machine (--host, --port, --user; the password
from the MYSQL_PWD environment variable), or inside a Docker container that runs the database (--docker; the
container's own MYSQL_ROOT_PASSWORD is used). --server names whose rules the catalog carries for the layer (acx.lua,
"Server rules"): `ace`, stock ACEmulator's (the default), or `acx`, Project ACX's. --show also prints what the
catalog holds for the creatures of that name.

For each creature weenie, a profile of digits:
    8 x 3 digits  its natural resistance to each damage type x 100 (ResistX, PropertyFloat 64-70 and 166; 1.0 when
                  absent; 9.99 at most): what DamageEvent and SpellProjectile multiply a hit by
    8 x 4 digits  its armor against each type: the average body part's base_Armor x ArmorModVsX (13-19 and 165; 1.0
                  when absent), which CalcArmorMod turns into the share of a weapon hit let through. Kept apart from
                  the resistance because Armor Cleaving, Armor Rending and Imperil change the armor, and rends,
                  cleaves and vulnerabilities the resistance
    the rest      its creature type (PropertyInt 2), which a slayer weapon is matched against; 0 when it has none
in the order slash pierce blunt cold fire acid lightning nether. Creatures of one profile share it (`p`), each
creature naming its profile by number (`c`).

Also: `rules` (see --server); `buff`, the spells that raise a weapon's hit and by how much (d: damage, Blood Drinker and Blood Thirst; e: a
caster's elemental damage, Spirit Drinker and Spirit Thirst; m: a launcher's modifier); `slayer`, the damage multiplier of each weapon weenie that has one (SlayerDamageBonus, PropertyFloat 138: the
appraisal does not tell it), and `imperil`, the armor a Project ACX Nether bomb's Imperil takes off at that server's
cap. Rerun after creature or spell data changes, then rerun patch_tank.py.
"""
import argparse, os, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__))
T = ['slash', 'pierce', 'blunt', 'cold', 'fire', 'acid', 'lightning', 'nether']
RES = [64, 65, 66, 68, 67, 69, 70, 166]      # in T's order
ARM = [13, 14, 15, 16, 17, 18, 19, 165]
IMPERIL = [20, 50, 75, 100, 150, 200]        # Imperil Other I-VI, the armor each takes off
SQL = """
select w.class_Id, ifnull((select avg(base_Armor) from weenie_properties_body_part b where b.object_Id=w.class_Id),0),
 ifnull((select group_concat(concat(f.type,':',f.value)) from weenie_properties_float f where f.object_Id=w.class_Id and f.type in (%s)),''),
 ifnull((select value from weenie_properties_int i where i.object_Id=w.class_Id and i.type=2),0),
 ifnull((select value from weenie_properties_string s where s.object_Id=w.class_Id and s.type=1),'')
from weenie w where w.type in (10,15,71);
""" % ','.join(map(str, RES + ARM))
SLAYER_SQL = "select object_Id, value from weenie_properties_float where type=138 and value>0 order by object_Id;"
# The spells that raise a weapon's hit while they are on its wielder or on it: damage (Blood Drinker, Blood Thirst:
# PropertyInt 44 and 360), a caster's elemental damage (Spirit Drinker, Spirit Thirst: PropertyFloat 152 and 170) and a
# launcher's modifier (PropertyFloat 63). stat_Mod_Type's bit 4 marks an integer property, bit 8 a float.
BUFF_SQL = """select id, case when stat_Mod_Key in (44,360) then 'd' when stat_Mod_Key in (152,170) then 'e' else 'm' end, stat_Mod_Val
from spell where stat_Mod_Val > 0 and ((stat_Mod_Key in (44,360) and (stat_Mod_Type & 4)) or (stat_Mod_Key in (152,170,63) and (stat_Mod_Type & 8)))
order by id;"""
SETTING_SQL = "select value from config_properties_long where `key`='acx_alchemist_imperil_max_level';"
# What differs between servers in how a weapon works, for acx.lua's "Server rules" (the defaults there are stock ACE's).
RULES = {
    'ace': '',
    'acx': 'armor_cleave_as_is=true,ignore_all_armor=0.15,loot_slayer=1.3,bombs={first=900890,last=900897,skill=38,tier=30004},',
}
ARGS = None

def query(db, sql, must=True):
    if ARGS.docker:
        cmd = ['docker', 'exec', '-i', ARGS.docker, 'sh', '-c', 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -N ' + db]
    else:
        cmd = ['mysql', '-N', '-h', ARGS.host, '-P', str(ARGS.port), '-u', ARGS.user, db]
    out = subprocess.run(cmd, input=sql, capture_output=True, text=True)
    if out.returncode != 0:
        if not must:
            return []
        sys.exit("gen_weak: the query failed: " + out.stderr[-300:])
    return [line.split('\t') for line in out.stdout.splitlines()]

def armor_mod(al):
    k = 200.0 / 3.0
    return k / (al + k) if al > 0 else (1.0 - al / k if al < 0 else 1.0)

def main():
    global ARGS
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--docker', help='the Docker container that runs the database')
    ap.add_argument('--host', default='127.0.0.1')
    ap.add_argument('--port', default=3306, type=int)
    ap.add_argument('--user', default='root')
    ap.add_argument('--world', default='ace_world', help="the world database's name")
    ap.add_argument('--shard', default='ace_shard', help="the shard database's name (Project ACX: its settings)")
    ap.add_argument('--server', default='ace', choices=sorted(RULES), help='whose weapon rules the catalog carries')
    ap.add_argument('--show', metavar='NAME', help='print the catalog\'s figures for creatures of this name')
    ARGS = ap.parse_args()
    rows, names = {}, {}
    for cols in query(ARGS.world, SQL):
        wcid, armor, floats, ctype, name = (cols + ['', ''])[:5]
        f = {int(k): float(v) for k, v in (p.split(':') for p in floats.split(',') if p)}
        if not f and float(armor) == 0:
            continue                      # no resistance and no armor in the data: an NPC or a prop, not fought
        res = ''.join('%03d' % min(999, max(0, round(f.get(r, 1.0) * 100))) for r in RES)
        arm = ''.join('%04d' % min(9999, max(0, round(float(armor) * f.get(a, 1.0)))) for a in ARM)
        rows[int(wcid)] = res + arm + str(int(ctype))
        names[int(wcid)] = name
    if not rows:
        sys.exit("gen_weak: no creatures read")
    profiles = sorted(set(rows.values()))
    index = {p: i + 1 for i, p in enumerate(profiles)}
    slayers = [(int(w), float(v)) for w, v in query(ARGS.world, SLAYER_SQL)]
    buffs = {'d': [], 'e': [], 'm': []}
    for sid, kind, val in query(ARGS.world, BUFF_SQL):
        buffs[kind].append((int(sid), float(val)))
    # Project ACX's cap on a Nether bomb's Imperil; no such setting elsewhere, and none is needed there
    cap = query(ARGS.shard, SETTING_SQL, must=False) if ARGS.server == 'acx' else []
    level = max(1, min(6, int(cap[0][0]))) if cap and cap[0] and cap[0][0].strip().isdigit() else 3
    with open(os.path.join(HERE, 'acxweak.lua'), 'w') as fh:
        fh.write("-- Generated by gen_weak.py from the server's data: do not edit. See gen_weak.py for what each digit is.\n"
                 "return {\nv=2,\nrules={%s},\nimperil=%d,\nslayer={" % (RULES[ARGS.server], IMPERIL[level - 1]))
        fh.write(','.join('[%d]=%s' % (w, ('%.3f' % v).rstrip('0').rstrip('.')) for w, v in slayers))
        fh.write('},\nbuff={')
        for kind in 'dem':
            fh.write('%s={%s},' % (kind, ','.join('[%d]=%s' % (s, ('%.3f' % v).rstrip('0').rstrip('.')) for s, v in buffs[kind])))
        fh.write('},\np={\n')
        for p in profiles:
            fh.write('"%s",\n' % p)
        fh.write('},\nc={\n')
        line = []
        for wcid in sorted(rows):
            line.append('[%d]=%d' % (wcid, index[rows[wcid]]))
            if len(line) == 12:
                fh.write(','.join(line) + ',\n')
                line = []
        if line:
            fh.write(','.join(line) + ',\n')
        fh.write('},\n}\n')
    size = os.path.getsize(os.path.join(HERE, 'acxweak.lua'))
    print(f"acxweak.lua: {len(rows)} creatures, {len(profiles)} profiles, {len(slayers)} slayer weapons, "
          f"{sum(len(v) for v in buffs.values())} weapon buff spells, rules of {ARGS.server}, {size // 1024} KB")
    if ARGS.show:
        want = ARGS.show.lower()
        for wcid in sorted(rows):
            if want in names[wcid].lower():
                p = rows[wcid]
                res = [int(p[i * 3:i * 3 + 3]) / 100 for i in range(8)]
                arm = [int(p[24 + i * 4:28 + i * 4]) for i in range(8)]
                share = sorted(((r * armor_mod(a), t, r, a) for r, a, t in zip(res, arm, T)), reverse=True)
                print(f"  {wcid} {names[wcid]} (creature type {p[56:]}): "
                      + ', '.join(f"{t} {s:.2f} (resist {r:.2f}, armor {a})" for s, t, r, a in share))

if __name__ == '__main__':
    main()
