# For server admins: adding your server's monsters

Players need none of this. The download already knows the game's standard monsters and uses stock ACEmulator's
weapon rules. This page is for a server that has creatures, spells or weapon rules of its own.

Your server gets one small file that holds only what differs from the standard list. The plugin picks it up by the
server's name, so your players use the same download as everyone else.

## Make your server's file

You need Python 3, the `mysql` client, and access to your world database.

```
# the database on this machine (the password is read from the MYSQL_PWD environment variable)
python3 gen_weak.py --host 127.0.0.1 --port 3306 --user root --world-name "My Server"

# the database in a Docker container
python3 gen_weak.py --docker my-db-container --world-name "My Server"
```

Use the name your world shows to clients. The file is used on any world whose name begins with it, so "My Server"
also covers "My Server Test". The command writes `acxweak_my_server.lua` and adds it to `acxservers.lua`. It prints
how many creatures are your own and how many differ from the standard list.

It reads these tables: `weenie`, `weenie_properties_float`, `weenie_properties_int`, `weenie_properties_string`,
`weenie_properties_bool`, `weenie_properties_body_part` and `spell`. Run it again when your creature or spell data
changes.

Only what is fought is listed. Creatures that cannot be attacked (NPCs, markers), creatures with no resistance and
no armor in the data, and practice dummies are left out.

To get it to your players, either send the two files as a pull request to this repository, so they ship in the
standard download, or build Tank yourself (see [DETAILS.md](DETAILS.md)) and hand out your build.

## Weapon rules

Most servers need nothing here. These are the places where Project ACX differs from stock ACEmulator; if your server
changed the same code, add an entry of your own to `RULES` in `gen_weak.py` and pass `--rules` with its name.

| Rule | Stock ACE | Project ACX | Where the server decides it |
|---|---|---|---|
| `armor_cleave_as_is` | false: an armor-cleaving weapon leaves 1 - (0.1 + 0.05 x its highest spell level) of the armor | true: a value under 1 is the share of armor left | `WorldObject.GetArmorCleavingMod` |
| `ignore_all_armor` | 0: armor is not looked at | 0.15 of the armor is left | `DamageEvent` |
| `loot_slayer` | 1.3, used only for a slayer weapon no list names | 1.3 | `SlayerDamageBonus` |
| `bombs` | none | the Alchemist's bombs (custom items) | Project ACX only |

`armor_cleave_as_is` is about Armor Cleaving alone, the fixed armor property on a weapon. Armor Rending (the imbue),
the elemental rends, and elemental cleaving such as fire cleaving work the same on both, so they need no rule.

The scoring follows these parts of ACEmulator. If your server changed one of them, the matching place in `acx.lua`
is the section "Weapons":

- `DamageEvent` and `SpellProjectile`: how a hit is put together.
- `Creature.GetResistanceMod`: a rend, a cleave and a vulnerability do not add up; the largest counts.
- `Creature_BodyPart` and `SkillFormula.CalcArmorMod`: armor.
- `WorldObject_Weapon`: the imbue formulas (`GetRendingMod`, `GetArmorRendingMod`, `GetCriticalStrikeMod`,
  `GetCripplingBlowMod`), critical hits, slayers.
- `BaseDamageMod` and `EnchantmentManager`: Blood Drinker, Blood Thirst, Spirit Drinker, Spirit Thirst.

## The standard list

`acxweak.lua` is made from stock ACEmulator world data (the ACE-World-16PY-Patches release, v0.9.296) with
`gen_weak.py --standard`. It only needs remaking when that data changes.
