# Tank for Pyreal: time-budget fix and smart weapon choice

A patched build of [Dereth's](https://github.com/dereth-network/dereth) Tank, the combat macro plugin of the Pyreal
client for Asheron's Call. Download it, drop it in, play. It works on any server built on ACEmulator, with nothing
to set up.

This project is not affiliated with Dereth. Tank is published by Dereth under the MIT license.

## Install

1. Download the zip from the [latest release](https://github.com/Detritus78/tank-acx-kit/releases/latest).
2. Copy your own routes, loot profiles and metas out of your current `tank` folder.
3. Replace the `tank` folder in Pyreal's plugins folder (on Linux `~/.config/pyreal/plugins/tank`) with the one from
   the zip, and put your own files back.
4. Start Pyreal. If you have never had Tank, turn it on once under `/plugin`.

Built on Tank 0.3.0, for Pyreal 0.4.1.

## What you get

| | Stock Tank | This build |
|---|---|---|
| Large inventories | Stops with "ran past its time budget" | Keeps running |
| Weapon choice | With Damage `auto` it cannot tell one weapon from another | Picks the weapon that hits that monster hardest |
| Spell element | With Damage `auto`, the first element on a fixed list | The element the monster is weakest to |
| Shield | Only beside a melee weapon, and only when named as Offhand | Also beside a thrown weapon, taken from your weapon list |
| Two monsters of one name | When one dies the other can be ignored | Each corpse is matched to the right monster |
| Armor banes | Each one cast on every piece in turn | Each one cast once for all your armor |

To have Tank choose weapons, add them to the weapon list on the Items page. With that list empty it uses your single
Weapon setting, as before.

## How it knows the monsters

It carries a list of the standard monsters you can fight (about 4,600) with their resistances and armor, the same
idea as VTank's built-in list. It scores each of your weapons against the monster by the server's own damage rules: rends and
cleaves, critical rolls and imbues, slayers, and weapon buffs such as Blood Drinker and Spirit Thirst.

A monster that is not on the list (a server's custom creature) is still fought with the best weapon by what the
weapon itself has; only the weakness part is missing for that monster.

Servers with custom monsters can add them. That is a job for the server's admin, done once, and players then get
it in the same download: see [SERVERS.md](SERVERS.md).

## Status

Played and confirmed so far: the time-budget fix, weapon choice with thrown weapons and bombs, and the shield. The
rest (melee and bow buffs, casters and spell elements, corpse matching) is covered by the kit's tests but is new in
play. Please report what you find in the repository's issues.

## More

- [DETAILS.md](DETAILS.md): how a weapon is scored, the log files, tuning, and building the kit yourself.
- [SERVERS.md](SERVERS.md): for server admins, adding a server's own monsters and rules.

The kit's code is under the MIT license. Tank is published by Dereth, also under MIT; the download carries their
license text.
