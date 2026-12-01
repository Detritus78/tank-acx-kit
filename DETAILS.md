# Details

## How a weapon is scored

The score is the hit the server would deal with that weapon on that monster, as far as the weapon decides it.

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

## The time budget

Pyreal stops a plugin that runs past a few milliseconds in one go. Tank reads every item in the packs many times a
tick, and each read is a call into the client, so with a few hundred items it runs over. The layer reads the
inventory once and reuses it, counts the work done, and pauses for a frame when a task has done enough. The cause
is described in [dereth issue 50](https://github.com/dereth-network/dereth/issues/50).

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

## Building it yourself

The kit does not fork Tank. A script applies the layer to an untouched copy, so a new Tank release is one more run.

You need Python 3 and Lua 5.4 (`lua` and `luac` on the PATH).

1. Get an untouched Tank folder: `dereth/plugins/tank` in the Dereth repository, at the version your Pyreal loads.
   (Pyreal 0.4.1 does not load Tank 0.4.0.)
2. Run:

   ```
   python3 patch_tank.py --src /path/to/untouched/tank
   ```

   This builds, checks every patched file, runs the tests, and installs to `~/.config/pyreal/plugins/tank`. Your
   own routes, profiles and metas in that folder are kept. Use `--dest DIR` for another folder and `--check` to
   build and verify without installing.

Never edit the installed folder by hand; the next build replaces it. The script stops with a message if the code it
expects in Tank has moved.

## Files

| File | What it is |
|---|---|
| `acx.lua` | The layer: the inventory snapshot, counted work and pauses, the weapon scoring |
| `acxweak.lua` | The standard list of monsters and spells |
| `acxweak_<server>.lua`, `acxservers.lua` | A server's own monsters and rules, and the list of those files |
| `gen_weak.py` | Makes those lists from a world database |
| `patch_tank.py` | Applies the kit to an untouched Tank and installs it |
| `test_acx.lua`, `test_buffs.lua`, `test_weak.lua`, `test_weak_server.lua` | The tests and their fixed samples |
