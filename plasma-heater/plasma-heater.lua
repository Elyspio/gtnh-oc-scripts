-- plasma-heater.lua
-- Drives an Extreme Temperature Fluctuation Purification Unit (GT5U, water
-- tier 5) through heating cycles with Helium Plasma and Super Coolant.
--
-- Mechanics (MTEPurificationUnitPlasmaHeater):
--   - temperature resets to 0K on recipe start;
--   - every 20 ticks the unit drains up to 10 L Helium Plasma (+100K per L)
--     from its plasma hatch and up to 100 L Super Coolant (-5K per L) from
--     its coolant hatch, all at once; temperature never goes below 0K;
--   - heating cycle: reach >= 10000K, then come back to exactly 0K;
--   - each completed cycle adds 33% success (base chance 0%);
--   - above 12500K the recipe is ruined and outputs steam.
--
-- Loop: wait until both hatches are empty, read the temperature, then either
-- add the plasma that brings it to 10000K (heating) or the coolant that brings
-- it back to 0K (cooling). Fastest cycle: 10 s heating + 20 s cooling, so 3
-- cycles (99%) fit in the 120 s purification cycle. A worst-case overshoot is
-- ~10100K, far from 12500K.
--
-- Setup: transposer(s) touching the plasma source and the plasma input hatch,
-- and the coolant source and the coolant input hatch (one or two
-- transposers); adapter touching the unit controller (gt_machine); tier 2
-- redstone card: the controller works only while wireless frequency
-- ENABLE_FREQUENCY is ON.
--
-- Usage: plasma-heater [headless | info]. Settings: plasma-heater.cfg.

local config = require("config")
local sides = require("sides")
local tui = require("tui")
local wl = require("waterline")

---------------------------------------------------------------- config ----

-- Defaults, overridden by plasma-heater.cfg (documented in plasma-heater.cfg.example).
local cfg = config.load("plasma-heater", {
  PLASMA_TRANSPOSER_ADDRESS = config.optional(),
  COOLANT_TRANSPOSER_ADDRESS = config.optional(),
  MACHINE_ADDRESS = config.optional(),
  PLASMA_SOURCE_SIDE = config.optional(),
  PLASMA_HATCH_SIDE = config.optional(),
  COOLANT_SOURCE_SIDE = config.optional(),
  COOLANT_HATCH_SIDE = config.optional(),
  MAX_CYCLES = 4,
  TIME_MARGIN = 2,
  ENABLE_FREQUENCY = config.optional(5),
  REDSTONE_ADDRESS = config.optional(),
  POLL_INTERVAL = 0.25,
})

------------------------------------------------------------- constants ----

local HEATING_POINT = 10000
local PLASMA_K_PER_L = 100
local COOLANT_K_PER_L = 5
local PLASMA_L_PER_S = 10
local COOLANT_L_PER_S = 100

local isPlasma = wl.fluidContaining("helium", "plasma")
local isCoolant = wl.fluidContaining("supercoolant")

----------------------------------------------------------------- state ----

local plasma, coolant           -- sources
local plasmaHatch, coolantHatch
local phase                     -- "heating" | "cooling" | nil (unknown)
local temperature, heatings, lastHeatings

local function setup()
  plasma = wl.findSource(wl.transposers(cfg.PLASMA_TRANSPOSER_ADDRESS), "Helium Plasma",
    isPlasma, cfg.PLASMA_SOURCE_SIDE)
  coolant = wl.findSource(wl.transposers(cfg.COOLANT_TRANSPOSER_ADDRESS), "Super Coolant",
    isCoolant, cfg.COOLANT_SOURCE_SIDE)
  plasmaHatch, coolantHatch = cfg.PLASMA_HATCH_SIDE, cfg.COOLANT_HATCH_SIDE

  local shared = plasma.t.address == coolant.t.address
  local function exclude(own)
    local ex = { [own.side] = true }
    if shared then
      ex[plasma.side], ex[coolant.side] = true, true
      if plasmaHatch then ex[plasmaHatch] = true end
      if coolantHatch then ex[coolantHatch] = true end
    end
    return ex
  end
  plasmaHatch = plasmaHatch
    or wl.findHatch(plasma.t, "plasma", isPlasma, exclude(plasma), "PLASMA_HATCH_SIDE")
  coolantHatch = coolantHatch
    or wl.findHatch(coolant.t, "coolant", isCoolant, exclude(coolant), "COOLANT_HATCH_SIDE")
  if shared and plasmaHatch == coolantHatch then
    error("plasma and coolant hatch resolved to the same side, set them in the config", 0)
  end
end

local function readSensors(cycle)
  local lines = cycle.sensors()
  temperature = wl.number(wl.find(lines, { "temperature" }))
  heatings = wl.number(wl.find(lines, { "heating", "cycle" }))
end

---------------------------------------------------------------- dosing ----

local function doseAction(source, hatch, key, need)
  return function()
    wl.refreshSource(source)
    local moved = wl.transferFluid(source, hatch, need)
    if moved == 0 then
      tui.alert(key, "no %s moved (empty source or hatch blocked)", key)
    else
      tui.clearAlert(key)
      tui.log("%dK, %s: +%d L %s (wanted %d)", temperature, phase, moved, key, need)
    end
  end
end

local function step(cycle)
  if cycle.new then
    phase = cycle.fromStart and "heating" or nil
    lastHeatings = nil
    wl.refreshSource(plasma)
    wl.refreshSource(coolant)
  end

  local pending = wl.fluidAmount(plasma.t, plasmaHatch, isPlasma)
    + wl.fluidAmount(coolant.t, coolantHatch, isCoolant)
  readSensors(cycle)
  if not temperature then
    tui.alert("sensor", "cannot read the temperature, run `plasma-heater info`")
    return nil
  end
  tui.clearAlert("sensor")
  if heatings and heatings ~= lastHeatings then
    if heatings > 0 then
      tui.log("heating cycles completed: %d", heatings)
    end
    lastHeatings = heatings
  end
  if pending > 0 then
    return nil
  end

  -- The machine switches to cooling at >= 10000K and back to heating at 0K.
  -- In between (e.g. after a reboot), assume cooling: bringing the unit to 0K
  -- is always safe.
  if temperature >= HEATING_POINT then
    phase = "cooling"
  elseif temperature == 0 then
    phase = "heating"
  elseif phase == nil then
    phase = "cooling"
  end

  -- A phase that cannot complete before the recipe ends is not started.
  if phase == "heating" then
    local need = math.ceil((HEATING_POINT - temperature) / PLASMA_K_PER_L)
    local duration = need / PLASMA_L_PER_S + HEATING_POINT / COOLANT_K_PER_L / COOLANT_L_PER_S
    if (heatings or 0) < cfg.MAX_CYCLES and cycle.remaining >= duration + cfg.TIME_MARGIN then
      return doseAction(plasma, plasmaHatch, "plasma", need)
    end
  else
    local need = math.ceil(temperature / COOLANT_K_PER_L)
    if cycle.remaining >= need / COOLANT_L_PER_S + cfg.TIME_MARGIN then
      return doseAction(coolant, coolantHatch, "coolant", need)
    end
  end
  return nil
end

--------------------------------------------------------------- display ----

local function rows()
  return {
    { string.format("Temperature     %s K  %s", tui.fmt(temperature), phase or ""),
      phase == "cooling" and tui.YELLOW or tui.WHITE },
    { string.format("Heating cycles  %s", heatings and string.format("%d", heatings) or "?"),
      (heatings or 0) >= 3 and tui.GREEN or tui.WHITE },
    { string.format("Helium Plasma   %s L", tui.fmt(plasma.amount)),
      plasma.amount < 300 and tui.RED or tui.WHITE },
    { string.format("Super Coolant   %s L", tui.fmt(coolant.amount)),
      coolant.amount < 6000 and tui.RED or tui.WHITE },
  }
end

wl.run({
  title = "Temperature Fluctuation",
  tier = 5,
  machine = "purificationunitplasmaheater",
  machineAddress = cfg.MACHINE_ADDRESS,
  enableFrequency = cfg.ENABLE_FREQUENCY,
  redstoneAddress = cfg.REDSTONE_ADDRESS,
  poll = cfg.POLL_INTERVAL,
  setup = setup,
  step = step,
  rows = rows,
  describe = function()
    return {
      string.format("plasma: %s, hatch: %s", wl.place(plasma.t, plasma.side), sides[plasmaHatch]),
      string.format("coolant: %s, hatch: %s", wl.place(coolant.t, coolant.side), sides[coolantHatch]),
    }
  end,
  inspect = function(cycle)
    readSensors(cycle)
    return { "parsed temperature: " .. tostring(temperature) .. ", heating cycles: " .. tostring(heatings) }
  end,
}, ...)
