# OpenComputers scripts

## flocculation.lua

Feeds exactly 900 000 L of Polyaluminium Chloride into a Flocculation
Purification Unit (water tier 3) at the start of each 120 s purification cycle,
for 100 % success (10 % base + 9 x 10 %).

### Setup

- PAC buffer tank (Super Tank, Quantum Tank, ...) kept filled by AE2 or a
  production line.
- Transposer touching both the buffer tank and an input hatch of the FPU
  (ZPM or higher, >= 900 000 L capacity). Nothing else with a fluid tank
  should touch the transposer, otherwise set `SOURCE_SIDE` / `HATCH_SIDE`.
- Adapter touching the FPU controller (exposes `gt_machine`, from Computronics).
- Computer connected to the transposer and the adapter (cable or direct).
- No other PAC source on the FPU input hatches.

### Behaviour

- Injects once per cycle, only when a cycle start is observed and the cycle is
  less than 10 s old.
- Skips the cycle if the buffer holds less than 900 000 L, or if the hatch
  already contains PAC.
- After a (re)boot mid-cycle, waits for the next cycle.
- The transposer blocks ~56 s after each 900 000 L transfer (OC rate limit
  16 000 L/s); this fits inside the 120 s cycle.
- Flocculation Waste Liquid output is not handled.

### Install

Copy `flocculation.lua` to `/home/flocculation.lua` on the computer (paste it
with `edit`, or `wget` it from a raw URL with an internet card), then run
`flocculation`.

Start on boot: append `flocculation` to `/home/.shrc`:

```sh
echo flocculation >> /home/.shrc
```

Settings live at the top of the file (`INJECT_AMOUNT`, sides, component
addresses).
