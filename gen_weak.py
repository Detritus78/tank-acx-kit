#!/usr/bin/env python3
"""Make the catalogs the layer (acx.lua) scores weapons with, from an ACEmulator world database.

    gen_weak.py [database] --standard                 writes acxweak.lua, the standard catalog
    gen_weak.py [database] --world-name "My Server"   writes acxweak_my_server.lua, that server's own
    [database] is  --docker CONTAINER  or  --host H --port P --user U  (password: the MYSQL_PWD environment variable)
    other options: --world DB, --shard DB, --rules ace|acx, --show NAME

The standard catalog is made once from stock ACEmulator world data (the ACE-World-16PY-Patches release) and ships with
the kit: it knows the game's own creatures and spells, which every server has. A server with creatures, spells or
rules of its own makes a catalog of its own with --world-name, run against its database: it holds only what differs
from the standard catalog, and the layer uses it when the world's name begins with that name. acxservers.lua, the list
of those catalogs, is rewritten each time.

A creature's profile is a string of digits:
    8 x 3 digits  its natural resistance to each damage type x 100 (ResistX, PropertyFloat 64-70 and 166; 1.0 when
                  absent; 9.99 at most): what DamageEvent and SpellProjectile multiply a hit by
    8 x 4 digits  its armor against each type: the average body part's base_Armor x ArmorModVsX (13-19 and 165; 1.0
                  when absent), which CalcArmorMod turns into the share of a weapon hit let through. Kept apart from
                  the resistance because Armor Cleaving, Armor Rending and Imperil change the armor, and rends,
                  cleaves and vulnerabilities the resistance
    the rest      its creature type (PropertyInt 2), which a slayer weapon is matched against; 0 when it has none
in the order slash pierce blunt cold fire acid lightning nether. Creatures of one profile share it (`p`), each
creature naming its profile by number (`c`). Only what is fought is listed: creatures that cannot be attacked (NPCs,
markers), those with no resistance and no armor in the data, and practice dummies are left out.

Also in a catalog: `rules` (--rules: where the server's weapon rules differ from stock ACEmulator's; see acx.lua,
"Server rules"); `buff`, the spells that raise a weapon's hit and by how much (d: damage, Blood Drinker and Blood
Thirst; e: a caster's elemental damage, Spirit Drinker and Spirit Thirst; m: a launcher's modifier); `slayer`, the
damage multiplier of each weapon weenie that has one (SlayerDamageBonus, PropertyFloat 138: the appraisal does not
tell it); and for Project ACX `imperil`, the armor a Nether bomb's Imperil takes off at that server's cap.
Run again after creature or spell data changes, then run patch_tank.py.
"""
import argparse, os, re, subprocess, sys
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
from weenie w where w.type in (10,15,71)
 and not exists (select 1 from weenie_properties_bool b where b.object_Id=w.class_Id and b.type=19 and b.value=0);
""" % ','.join(map(str, RES + ARM))
# Only what is fought belongs in a catalog. Left out: creatures that cannot be attacked (PropertyBool 19, Attackable,
# set false: NPCs, markers), creatures with no resistance and no armor in the data, and practice dummies (by name).
NOT_FOUGHT = re.compile(r'\bdummy\b', re.I)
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

def num(v):
    return ('%.3f' % v).rstrip('0').rstrip('.')

def read_database():
    """(rows: wcid -> profile, names: wcid -> name, slayers: wcid -> multiplier, buffs: kind -> {spell: value})"""
    rows, names = {}, {}
    for cols in query(ARGS.world, SQL):
        wcid, armor, floats, ctype, name = (cols + ['', ''])[:5]
        f = {int(k): float(v) for k, v in (p.split(':') for p in floats.split(',') if p)}
        if (not f and float(armor) == 0) or NOT_FOUGHT.search(name):
            continue                      # nothing to go by, or a practice dummy
        res = ''.join('%03d' % min(999, max(0, round(f.get(r, 1.0) * 100))) for r in RES)
        arm = ''.join('%04d' % min(9999, max(0, round(float(armor) * f.get(a, 1.0)))) for a in ARM)
        rows[int(wcid)] = res + arm + str(int(ctype))
        names[int(wcid)] = name
    if not rows:
        sys.exit("gen_weak: no creatures read")
    slayers = {int(w): float(v) for w, v in query(ARGS.world, SLAYER_SQL)}
    buffs = {'d': {}, 'e': {}, 'm': {}}
    for sid, kind, val in query(ARGS.world, BUFF_SQL):
        buffs[kind][int(sid)] = float(val)
    return rows, names, slayers, buffs

def read_catalog(path):
    """What a catalog written by write_catalog holds: (rows, slayers, buffs)."""
    text = open(path).read()
    def block(name):
        m = re.search(r'(?m)^%s=\{(.*?)^\},?$' % name, text, re.S) or re.search(r'%s=\{([^{}]*)\}' % name, text)
        return m.group(1) if m else ''
    profiles = re.findall(r'"(\d+)"', block('p'))
    rows = {int(w): profiles[int(n) - 1] for w, n in re.findall(r'\[(\d+)\]=(\d+)', block('c'))}
    slayers = {int(w): float(v) for w, v in re.findall(r'\[(\d+)\]=([\d.]+)', block('slayer'))}
    buffs = {}
    for kind in 'dem':
        m = re.search(r'\b%s=\{([^{}]*)\}' % kind, re.search(r'buff=\{(.*?\})\s*,?\s*\},', text, re.S).group(1))
        buffs[kind] = {int(s): float(v) for s, v in re.findall(r'\[(\d+)\]=([\d.]+)', m.group(1) if m else '')}
    return rows, slayers, buffs

def write_catalog(path, rows, slayers, buffs, head):
    profiles = sorted(set(rows.values()))
    index = {p: i + 1 for i, p in enumerate(profiles)}
    with open(path, 'w') as fh:
        fh.write("-- Generated by gen_weak.py from a server's world data: do not edit. See gen_weak.py for what each digit is.\n"
                 "return {\nv=2,\n" + head + "slayer={")
        fh.write(','.join('[%d]=%s' % (w, num(slayers[w])) for w in sorted(slayers)))
        fh.write('},\nbuff={')
        for kind in 'dem':
            fh.write('%s={%s},' % (kind, ','.join('[%d]=%s' % (s, num(buffs[kind][s])) for s in sorted(buffs[kind]))))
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
    return len(profiles)

def write_servers():
    """acxservers.lua: the servers' own catalogs lying beside this script."""
    mods = sorted(f[:-4] for f in os.listdir(HERE) if re.fullmatch(r'acxweak_[a-z0-9_]+\.lua', f))
    with open(os.path.join(HERE, 'acxservers.lua'), 'w') as fh:
        fh.write("-- Generated by gen_weak.py: the catalogs of servers with creatures, spells or rules of their own.\n"
                 "return { %s }\n" % ', '.join('"%s"' % m for m in mods))
    return mods

def show(rows, names, want):
    for wcid in sorted(rows):
        if want in names.get(wcid, '').lower():
            p = rows[wcid]
            res = [int(p[i * 3:i * 3 + 3]) / 100 for i in range(8)]
            arm = [int(p[24 + i * 4:28 + i * 4]) for i in range(8)]
            share = sorted(((r * armor_mod(a), t, r, a) for r, a, t in zip(res, arm, T)), reverse=True)
            print(f"  {wcid} {names[wcid]} (creature type {p[56:]}): "
                  + ', '.join(f"{t} {s:.2f} (resist {r:.2f}, armor {a})" for s, t, r, a in share))

def main():
    global ARGS
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    what = ap.add_mutually_exclusive_group(required=True)
    what.add_argument('--standard', action='store_true', help='write acxweak.lua, the standard catalog')
    what.add_argument('--world-name', metavar='NAME', help="write that server's own catalog: what differs from the standard one")
    ap.add_argument('--docker', help='the Docker container that runs the database')
    ap.add_argument('--host', default='127.0.0.1')
    ap.add_argument('--port', default=3306, type=int)
    ap.add_argument('--user', default='root')
    ap.add_argument('--world', default='ace_world', help="the world database's name")
    ap.add_argument('--shard', default='ace_shard', help="the shard database's name (Project ACX: its settings)")
    ap.add_argument('--rules', default='ace', choices=sorted(RULES), help="whose weapon rules a server's own catalog carries")
    ap.add_argument('--show', metavar='NAME', help='print the figures for creatures of this name')
    ARGS = ap.parse_args()
    rows, names, slayers, buffs = read_database()
    standard = os.path.join(HERE, 'acxweak.lua')
    if ARGS.standard:
        n = write_catalog(standard, rows, slayers, buffs, '')
        print(f"acxweak.lua: {len(rows)} creatures, {n} profiles, {len(slayers)} slayer weapons, "
              f"{sum(len(v) for v in buffs.values())} weapon buff spells, {os.path.getsize(standard) // 1024} KB")
    else:
        if not os.path.isfile(standard):
            sys.exit("gen_weak: no acxweak.lua beside the script to compare with (the standard catalog ships with the kit)")
        base_rows, base_slayers, base_buffs = read_catalog(standard)
        own_rows = {w: p for w, p in rows.items() if base_rows.get(w) != p}
        own_slayers = {w: v for w, v in slayers.items() if abs(base_slayers.get(w, -1) - v) > 0.0005}
        own_buffs = {k: {s: v for s, v in buffs[k].items() if abs(base_buffs[k].get(s, -1) - v) > 0.0005} for k in 'dem'}
        head = 'world="%s",\nrules={%s},\n' % (ARGS.world_name.replace('\\', '').replace('"', ''), RULES[ARGS.rules])
        if ARGS.rules == 'acx':
            # Project ACX's cap on a Nether bomb's Imperil
            cap = query(ARGS.shard, SETTING_SQL, must=False)
            level = max(1, min(6, int(cap[0][0]))) if cap and cap[0] and cap[0][0].strip().isdigit() else 3
            head += 'imperil=%d,\n' % IMPERIL[level - 1]
        slug = re.sub(r'[^a-z0-9]+', '_', ARGS.world_name.lower()).strip('_')
        if not slug:
            sys.exit("gen_weak: --world-name needs letters or digits")
        path = os.path.join(HERE, 'acxweak_%s.lua' % slug)
        write_catalog(path, own_rows, own_slayers, own_buffs, head)
        changed = sum(1 for w in own_rows if w in base_rows)
        print(f"{os.path.basename(path)}: for worlds named \"{ARGS.world_name}...\": {len(own_rows) - changed} creatures of its own, "
              f"{changed} changed from the standard, {len(own_slayers)} slayer weapons, "
              f"{sum(len(v) for v in own_buffs.values())} buff spells, rules of {ARGS.rules}, {os.path.getsize(path) // 1024} KB")
    print("acxservers.lua:", ', '.join(write_servers()) or '(none)')
    if ARGS.show:
        show(rows, names, ARGS.show.lower())

if __name__ == '__main__':
    main()
