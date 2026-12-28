# GTNH OpenComputers scripts

[OpenComputers](https://github.com/GTNewHorizons/OpenComputers) scripts for
GregTech: New Horizons, with a TUI and automatic updates.

| Script | Machine |
| --- | --- |
| `flocculation` | Flocculation Purification Unit (water tier 3) |
| `ph-neutralizer` | pH Neutralization Purification Unit (tier 4) |
| `plasma-heater` | Extreme Temperature Fluctuation Purification Unit (tier 5) |
| `uv-treatment` | High Energy Laser Purification Unit (tier 6) |
| `degasser` | Residual Decontaminant Degasser Purification Unit (tier 7) |
| `elemental-duplicator` | GT++ Elemental Duplicator, stocked from AE2 |
| `lsc` | Lapotronic Super Capacitor, wireless charging control |

## Install

On an OpenOS computer with an **internet card**:

```sh
wget https://raw.githubusercontent.com/Elyspio/gtnh-oc-scripts/main/oc-update.lua /home/oc-update.lua
/home/oc-update.lua install degasser
```

This downloads the script, its settings template and the shared libraries, and
starts it on every boot. Check the detected sides before the first reboot
(water scripts only):

```sh
/home/degasser/degasser.lua info
```

Water scripts can also be installed by tier number: `install 7` is
`install degasser`. Tiers 1, 2 and 8 have no script.

One script starts on boot per computer: installing another one replaces it in
`/home/.shrc`. Arguments are kept: `oc-update install degasser headless`.

## Updates

On every boot, `oc-update` downloads what changed on the `main` branch, then
starts the script. If GitHub cannot be reached or a file is damaged, nothing is
replaced and the installed version starts.

| Command | |
| --- | --- |
| `/home/oc-update.lua` | compares the installed files with GitHub |
| `/home/oc-update.lua update` | updates without a reboot (restart the script) |

- **Any push to `main` reaches the computers on their next boot.** There is no
  rollback in game: revert the commit instead.
- Files edited in game are overwritten when they change on GitHub. Only the
  `.cfg` and `.data` files are yours.
- GitHub allows 60 requests per hour and per IP; a boot uses 2. Its answers are
  cached: a push takes about a minute to be seen.

## Settings

Most components are detected by default. The LSC uses a fixed address. To change settings, edit
`/home/<script>/<script>.cfg`: it is a copy of the template, with every option
documented and commented out: remove the leading `--` to apply one.

```lua
HATCH_SIDE = "top"
TRANSPOSER_ADDRESS = "1a2b"
```

- Updates never touch the `.cfg`. New options appear in `.cfg.example`.
- An unknown option or a value of the wrong type stops the script with an error.

## Files

```
/home/oc-update.lua
/home/lib/tui.lua         screen, log, alerts, prompts, main loop
/home/lib/config.lua      reads the .cfg files
/home/lib/waterline.lua   water purification: detection, sensors, cycle
/home/<script>/           <script>.lua, .cfg, .cfg.example
```

## Water purification scripts

Modes: `<script>` (TUI, or logs without a screen), `<script> headless` (logs to
stdout), `<script> info` (detected sides, sensors, then exits).

### Common setup

- Adapter touching the unit controller (exposes `gt_machine`, from
  Computronics). The controller is found by its name, so the adapter may also
  touch hatches.
- Transposers must touch the **front face** of the unit's hatches and buses.
- One computer network per unit is simplest. When units share a network, set
  the transposer addresses in each `.cfg`.
- Optional: `ENABLE_FREQUENCY` mirrors a wireless redstone frequency (WR-CBE,
  tier 2 redstone card) onto the controller (`setWorkAllowed`). When it turns
  OFF, the running recipe still finishes and keeps being served. Set to 5 for
  `plasma-heater`, off for the others.

### Common behaviour

```
T7 Residual Degasser | RUNNING
[##############..............................]  38 / 120 s  success 100%

Signal 0101: Krypton + Neutronium
State  OK   output x1.00
...
[p]ause [r]escan [q]uit   cycles 12  average 100%
```

- State is read from the controller sensors on every poll, so a reboot
  mid-cycle resumes where it was.
- When the detection fails, `info` lists what each transposer touches.
- Setup problems (empty source, missing component) are shown and retried every
  10 s: the script can start before the rest of the line.
- `p` stops moving anything (the unit keeps running), `r` detects components
  and sides again, `q` quits.
- Beeps once per problem (empty source, blocked hatch, lost cycle, ...).
- The average covers the last 20 cycles.

### flocculation (tier 3)

Feeds exactly 900 000 L of Polyaluminium Chloride per 120 s cycle, for 100 %
success (10 % base + 9 x 10 %).

- Transposer touching the PAC buffer tank and an input hatch of the unit (EV or
  higher). No other PAC source on the unit.
- Injects one 100 000 L level at a time (~6 s each, OC rate limit 16 000 L/s).
- With a low stock, injects only full levels: a partial one is penalised.
- Flocculation Waste Liquid output is not handled.

### ph-neutralizer (tier 4)

Keeps the unit at exactly 7.00 pH with Sodium Hydroxide Dust (+0.01 pH each)
and Hydrochloric Acid (-0.01 pH per 10 L).

- Transposer touching the NaOH source, the HCl source, the alkaline input bus
  and the acid input hatch. Two transposers work too, one for the items
  and one for the fluids: they are detected when both sources are filled.
- If detection fails (e.g. an ME interface exposing both items and tanks), set
  the `*_SIDE` values.
- Doses `round((7 - pH) * 100)` steps once the previous dose is consumed.
  Partial doses are corrected on the next pass.

### plasma-heater (tier 5)

Runs heating cycles: Helium Plasma up to 10 000 K, then Super Coolant back to
0 K. Each cycle adds 33 % success; 3 cycles (99 %) fit in 120 s.

- Transposer touching the plasma source and the plasma input hatch (bottom left
  of the chamber), and transposer touching the coolant source and the coolant
  input hatch (front bottom center of the tower). One transposer touching all
  four works too, but then set `PLASMA_HATCH_SIDE` and `COOLANT_HATCH_SIDE`.
- Doses only when both hatches are empty: worst case ~10 100 K, far from the
  12 500 K ruin limit.
- Does not start a phase that cannot finish before the recipe ends.
- After a reboot between 0 and 10 000 K, cools to 0 K first.

### uv-treatment (tier 6)

Swaps the 9 lenses when the unit asks for them: 10 % success each, 90 % in
total. Add the 15 % water boost (10 % of the output as Grade 6 water in an input
hatch) to reach 100 %.

- Transposer touching the front face of the Lens Housing and an inventory
  holding one of each lens: Orundum, Amber, Aer, Emerald, Mana Diamond, Blue
  Topaz, Amethyst, Fluor-Buergerite, Dilithium. Keep a free slot in it.
- The controller names the lens it needs; the Lens Indicator Hatch is part of
  the structure, but its signal is not used.
- Swaps only while the unit waits for a lens, so none is removed too early. Do
  not touch the housing by hand during a cycle.
- After a server restart mid-cycle, the unit forgets its lens order: the script
  waits for the next cycle.

### degasser (tier 7)

Reads the 4-bit control signal and inserts the exact amounts:

| Signal | Insert |
| --- | --- |
| no bit | 10 000 L Super Coolant |
| bit 1 | bits 2-3 = 0: 10 000 L Helium, 1: 7 500 L Neon, 2: 5 000 L Krypton, 3: 2 500 L Xenon |
| bit 2 | 1 440 L Molten Superconductor Base |
| bit 3 | 4 608 L Molten Neutronium |
| bit 4 | nothing, whatever the other bits |

- Transposer(s) touching the sources (tanks, or fluid interfaces holding up to
  6 fluids) and one input hatch of the unit each. Give this hatch to the script
  only: Grade 6 water goes through another one.
- In a fluid interface, configure at least the amounts above.
- Fill all sources before the first start: an empty tank looks like a hatch.
  Otherwise set `HATCH_SIDES`.
- `SUPERCONDUCTORS` lists the allowed bases, best first (UMV x2 output, UIV
  x1.75, UEV x1.5, UHV x1.25, UV x1). The first one with 1 440 L in stock is
  used: remove the tiers you want to keep.
- If one requested fluid is short, inserts nothing: the cycle would fail anyway.
- The Control Hatch is part of the structure, but its redstone signal is not
  used.

## lsc

Connect an adapter to the Lapotronic Super Capacitor controller and install a
tier 2 redstone card (WR-CBE). Run `/home/oc-update.lua install lsc` and check
`LSC_ADDRESS` and `FREQUENCY` in `/home/lsc/lsc.cfg` before starting.

Run `/home/lsc/lsc.lua` for the live charge bar, stored EU, capacity, thresholds,
wireless output and event log. Add `headless` to log changes without a screen.

Every second, the script requests charging on frequency 1 at or below
`MIN_EU` (19.025e12 EU) and switches off at or above `MAX_EU` (38.05e12 EU).
These fixed targets provide about 1 h and 2 h of reserve at 20 TPS with a
total draw of 264.23 M EU/t including passive loss. Actual runtime varies
with load. On smaller capacitors, each threshold is limited to its percentage of
capacity (`MIN_PERCENT` = 70, `MAX_PERCENT` = 80). The EU limits also apply
to existing installations. Add the two EU settings to `lsc.cfg` to tune them.
Set `USE_EU_LIMITS = false` for percentage-only control. Fractional values
are accepted, e.g. `MIN_PERCENT = 0.005` and `MAX_PERCENT = 0.01`.

The bar shows stored energy relative to the effective OFF threshold, so
the number can exceed 100%. Between thresholds the output stays unchanged.
Changing the card's frequency resets its output to OFF.

`Delta 5s` shows the net change in stored EU over the last five seconds
and the average EU/t (20 TPS). Green means charging, red means discharging.
The script interpolates between readings and shows `--` until it has five
seconds of data after startup or a read error.

On screens of at least 64 x 24, press `t` to cycle both charts through
5 min, 30 min (default), 1 h, 6 h and 24 h. Energy history shows the latest
charge per column with orange ON and green OFF lines. Power bars show the
mean net EU/t per column. History stays in memory and resets on restart.
Smaller screens keep the readings and events without charts.

- **Reserve** estimates runtime at the LSC's average output plus passive
  loss. Without these sensors, `net` estimates runtime from declining stored
  energy while the charging signal is off.
- **ON in / OFF in** projects the next threshold at the current five-second
  rate. A dash means no estimate is available.
- **Duty** is the percentage of observed session time with wireless output ON.
  It measures the charging request, not actual generator runtime or fuel use.

Click **[S] Start now** or press `s` to request charging before reaching the
lower threshold. The controller checks the charge again and stops normally
at the upper threshold. Start is unavailable when paused, already ON, at or
above the target, or during a read error.

Press `p` to pause or resume control while monitoring continues, or `q` to
quit. Both pause and quit leave the output unchanged. If a reading fails,
the script alerts once and retries on the next poll.

## elemental-duplicator

Keeps several elements (items or fluids) stocked in AE2 with one GT++
Elemental Duplicator. The programmed circuit N in the Data Orb Repository
selects the orb in slot N; the script sets a ghost circuit through Computronics
(`gt_machine.setCircuitConfiguration`, Computronics >= 1.9.13-GTNH), so no
circuit item is involved. A TUI edits which element to keep at which level.

### Setup

- Data Orb Repository with one Elemental-Scan orb per element (slots 1-16).
- Adapter touching the **Data Orb Repository** (not the controller: the orb is
  selected by the repository circuit).
- Adapter touching an ME controller or ME interface (stock reads).
- Optional: adapter touching the controller, for the `machine active/idle`
  status in the header.
- UU-Matter kept in an input hatch (ME interface, stocking hatch, ...).
- Outputs into ME: output bus for items, output hatch for gases (H, He, N, O,
  ... come out as fluids).
- Components are auto-detected (`hatch.input_bus.elementalorbholder` /
  `gtpp.multimachine.replicator` meta names; ME = any component with
  `getItemsInNetwork`, controllers first). Set the `*_ADDRESS` options if
  detection fails. On a missing ME component the error lists every
  connected component type.

### Behaviour

- Every 5 s: reads the AE2 stock of each element. Runs the enabled element
  furthest below its min (relative deficit) until it reaches its max, then
  picks the next one. Nothing below min: removes the circuit (machine idle).
- The orb is only read when a recipe starts: switching never breaks the
  running batch, but expect up to one batch of overshoot.
- If another element is below its min, the running one is switched out after
  `MAX_RUN_SECONDS` (600 s), so a long refill cannot starve the others.
- Pause (`p`), quit and errors remove the circuit (`CLEAR_ON_EXIT`).
- While a TUI prompt is open, the control loop waits (current circuit kept).
- A wrong item id or fluid name reads as 0 forever: that element would run
  until its time slice ends. Check that the Stock column moves.

### TUI

```
Elemental Duplicator | circuit 3 | machine active | UU 1.20M L
 Slot  Element                          Stock       Min       Max  State
    3  Iridium Dust                       500      1000      2000  RUN
    5  Hydrogen                       50.0k L  100.0k L  200.0k L  LOW
[Up/Down] select [a]dd [e]dit [d]elete [space] on/off [p]ause [q]uit
```

- `a` add: orb slot, item or fluid, then min / max (`10k`, `2.5M` accepted).
  Items: exact label as shown in ME (`Iridium Dust`), or an id like
  `gregtech:gt.metaitem.01:2032` when the element is not in ME yet (NEI shows
  ids with advanced tooltips, F3+H). Fluids: substring of the label or name.
- `e` edit slot / min / max, `d` delete, `space` enable / disable.
- State: `RUN` running, `LOW` below min and waiting, `OK`, `OFF` disabled,
  `ERR` stock unreadable.
- Targets are saved to `/home/elemental-duplicator/elemental-duplicator.data`.
  Those of the older `/home/elemental-duplicator.cfg` are read when it does not
  exist yet.

`elemental-duplicator headless` runs the control loop without the TUI and logs
every switch.
