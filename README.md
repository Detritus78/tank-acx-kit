# Tank for Pyreal: time-budget layer and weapon choice

A patch kit for [Dereth's](https://github.com/dereth-network/dereth) Tank, the combat macro plugin of the Pyreal
client for Asheron's Call. It was made for the Project ACX server and is written so that other servers built on
ACEmulator can use it too.

It does not fork Tank. It is a small layer (`acx.lua`), a creature catalog made from your server's own data
(`acxweak.lua`), and a script (`patch_tank.py`) that applies both to an untouched copy of Tank. When Dereth releases
a new Tank you run the script again.

This project is not affiliated with Dereth. Tank is theirs, under the MIT license.

Tested with Tank 0.3.0 on Pyreal 0.4.1. The kit also builds against Tank 0.4.0.

## What it changes

| Area | Before | With the kit |
|---|---|---|
| Time budget | With a few hundred items in the packs, Tank is stopped with "ran past its time budget" | The inventory is read once and reused, and long work is spread over frames |
| Weapon choice | With Damage `auto`, Tank cannot tell one weapon from another | Each weapon is scored by the hit the server would deal with it on that monster |
| Spell element | With Damage `auto`, the first element of a fixed list | The element the monster is weakest to, of those the character knows |
| Shield | Only taken up beside a melee weapon, and only when named as Offhand | Also beside a thrown weapon, and the shield in the Items page's weapon list is used |
| Two monsters of one name | When one dies the other can be marked dead and ignored | The corpse is matched to the monster lying where the corpse is |
| Steering by hand | A monster is left alone for 30 seconds if you move while Tank wants to walk | The walk is tried again in a moment |
| Errors | Shown in chat only | Also kept whole in a file, with a line of timing figures every 15 seconds |

The time-budget problem and its cause are described in
[dereth issue 50](https://github.com/dereth-network/dereth/issues/50).

## Install the ready-built Tank

The release download is Tank with the kit already applied, and with Project ACX's creature catalog and rules.

1. Copy your own routes, loot profiles and metas out of your current Tank folder.
2. Replace the `tank` folder in Pyreal's plugins folder (on Linux `~/.config/pyreal/plugins/tank`) with the one from
   the download, and put your own files back.
3. In game: `/plugin reload network.dereth.tank`, or restart Pyreal.

On a server other than Project ACX, make your own catalog first (see Porting). Without one for your server, Tank
still chooses by what each weapon is, but not by what the monster is weak to.

## Build it yourself

You need Python 3 and Lua 5.4 (`lua` and `luac` on the PATH).

1. Get an untouched Tank folder: `dereth/plugins/tank` in the Dereth repository, at the version your Pyreal loads.
   (Pyreal 0.4.1 does not load Tank 0.4.0.)
2. Run:

   ```
   python3 patch_tank.py --src /path/to/untouched/tank
   ```

   This builds, checks every patched file, runs the tests, and installs to `~/.config/pyreal/plugins/tank`.
   Your own routes, profiles and metas in that folder are kept. Use `--dest DIR` for another folder and `--check`
   to build and verify without installing.

Never edit the installed folder by hand; the next build replaces it. The script always starts from the untouched
copy, and it stops with a message if the code it expects in Tank has moved.

## Porting to another server

Three things are specific to a server: its creatures, its spells, and a few rules.

**1. Make the catalog from your own world database.** `gen_weak.py` reads an ACEmulator world database with the
`mysql` client and writes `acxweak.lua`. Every creature is read, custom ones included.

```
# the database on this machine (the password is read from the MYSQL_PWD environment variable)
python3 gen_weak.py --host 127.0.0.1 --port 3306 --user root --server ace

# the database in a Docker container
python3 gen_weak.py --docker my-db-container --server ace

# check one creature
python3 gen_weak.py --docker my-db-container --server ace --show "olthoi needler"
```

It reads these tables: `weenie`, `weenie_properties_float`, `weenie_properties_int`, `weenie_properties_string`,
`weenie_properties_body_part` and `spell`. Run it again whenever creature or spell data changes.

**2. Pick the rules.** `--server ace` is stock ACEmulator and is the default. `--server acx` is Project ACX. If your
server changed any of these, add an entry of your own to `RULES` in `gen_weak.py`:

| Rule | Stock ACE | Project ACX | Where the server decides it |
|---|---|---|---|
| `armor_cleave_as_is` | false: an armor-cleaving weapon leaves 1 - (0.1 + 0.05 x its highest spell level) of the armor | true: a value under 1 is the share of armor left | `WorldObject.GetArmorCleavingMod` |
| `ignore_all_armor` | 0: armor is not looked at | 0.15 of the armor is left | `DamageEvent` |
| `loot_slayer` | 1.3, used only for a slayer weapon the catalog does not list | 1.3 | `SlayerDamageBonus` |
| `bombs` | none | the Alchemist's bombs (custom items) | Project ACX only |

These rules are only the places where the two servers differ. `armor_cleave_as_is` is about Armor Cleaving alone,
the fixed armor property on a weapon. Armor Rending (the imbue), the elemental rends, and elemental cleaving such as
fire cleaving work the same on both servers, so they need no rule; all of them are counted in the scoring below.

**3. Build** with `patch_tank.py` as above.

The scoring follows these parts of ACEmulator. If your server changed one of them, the matching place in `acx.lua`
is the section "Weapons":

- `DamageEvent` and `SpellProjectile`: how a hit is put together.
- `Creature.GetResistanceMod`: a rend, a cleave and a vulnerability do not add up; the largest counts.
- `Creature_BodyPart` and `SkillFormula.CalcArmorMod`: armor.
- `WorldObject_Weapon`: the imbue formulas (`GetRendingMod`, `GetArmorRendingMod`, `GetCriticalStrikeMod`,
  `GetCripplingBlowMod`), critical hits, slayers.
- `BaseDamageMod` and `EnchantmentManager`: Blood Drinker, Blood Thirst, Spirit Drinker, Spirit Thirst.

The tests (`lua test_acx.lua`) use a small fixed sample, so they give the same answer on any server. One of them
checks that your generated catalog is well formed.

## How a weapon is scored

| Part | Fixed on the weapon | Grows with the character's base skill |
|---|---|---|
| Resistance | Resistance cleaving | Rending imbue, up to x2.5 |
| Armor | Armor cleaving | Armor Rending imbue, down to 40% of the armor |
| Critical chance | Its own critical frequency (Biting Strike) | Critical Strike imbue, up to 50% |
| Critical damage | Its own critical multiplier (Crushing Blow) | Crippling Blow imbue, up to x6 |
| Slayer | Its multiplier against the creature type it names | |
| Buffs | The weapon's own Blood Drinker and Blood Thirst; a caster's Spirit Drinker and Spirit Thirst | |

- Among weapons of one kind the score is multiplied by the weapon's average hit. For a launcher that is the
  ammunition's damage plus the launcher's elemental bonus, times its modifier.
- Of one spell category only the strongest buff counts, so a weapon's own Blood Drinker adds nothing under a
  stronger one the character cast. A cantrip adds on top, at its real value from the spell table.
- A monster row that names a damage type keeps to weapons of that type.
- The weapon in hand stays unless another is 10% better. A weapon that is the better one by less than that on three
  monsters running is taken up anyway.
- Casters are chosen among when the weapon list on the Items page names no other weapon.
- Each listed weapon is appraised once when Tank first chooses, then every 15 minutes.

Not counted: chance to hit (Heart Seeker, attack bonus) and weapon speed.

## Reading what happened

In Tank's data folder (on Linux `~/.config/pyreal/plugin-data/network.dereth.tank/`):

- `tank-errors-<Character>.txt`: every error Tank's loop caught, whole, the last 200.
- `tank-acx-<Character>.txt`: one line every 15 seconds with the ticks, the pauses, the most work done between two
  pauses, and how many reads were answered without asking the client.

In Tank's own log, each change of weapon is one line:

```
Skeleton Captain: Concussion Bomb (blunt, 111.73) over Lightning Bomb [AC] (lightning, 58.20)
```

## Tuning

`LIMIT` in `acx.lua` is the work a task does before it pauses for a frame. If budget errors still appear, lower
it. If Tank feels slow to react and there are no errors, raise it. Then build again and reload Tank.

## Files

| File | What it is |
|---|---|
| `acx.lua` | The layer: the inventory snapshot, counted work and pauses, the weapon scoring |
| `acxweak.lua` | The creature catalog, generated. The one in this repository is Project ACX's |
| `gen_weak.py` | Makes the catalog from a world database |
| `patch_tank.py` | Applies the kit to an untouched Tank and installs it |
| `test_acx.lua`, `test_weak.lua` | The tests and their fixed sample catalog |

## License

The kit's code is under the MIT license (see `LICENSE`). Tank is Dereth's, also MIT; the ready-built download
carries their license text. `acxweak.lua` is data generated from a server's world database, which for Project ACX is
built on ACEmulator's world data.
