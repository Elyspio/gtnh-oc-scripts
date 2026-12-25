-- ph-neutralizer.lua
-- Keeps a pH Neutralization Purification Unit (GT5U, water tier 4) at exactly
-- 7.00 pH by dosing Sodium Hydroxide Dust and Hydrochloric Acid.
--
-- Mechanics (MTEPurificationUnitPhAdjustment):
--   - each cycle starts at a random pH in [4.5, 9.5), rounded to 0.01;
--   - every 20 ticks the unit drains ALL NaOH dust from its special input bus
--     (+0.01 pH per dust) and ALL HCl from its special input hatch
--     (-0.01 pH per 10 L, remainder below 10 L is wasted);
--   - the recipe succeeds if pH is within 7 +- 0.05 at the end of the cycle;
--   - pH 0 or 14 shuts the machine down.
--
-- Loop: wait until both special hatches are empty (previous dose consumed),
-- read pH from the controller, dose the exact correction, repeat. Partial
-- doses (full bus, low stock) self-correct on the next pass.
--
-- Setup: transposer touching the NaOH source inventory, the HCl source tank,
-- the NaOH input bus and the HCl input hatch of the unit; adapter touching the
-- unit controller (gt_machine). Two transposers are supported, see config.
--
-- Usage: ph-neutralizer [headless | info]. Settings: ph-neutralizer.cfg.

local config = require("config")
local sides = require("sides")
local tui = require("tui")
local wl = require("waterline")

---------------------------------------------------------------- config ----

-- Defaults, overridden by ph-neutralizer.cfg (documented in ph-neutralizer.cfg.example).
local cfg = config.load("ph-neutralizer", {
  ITEM_TRANSPOSER_ADDRESS = config.optional(),
  FLUID_TRANSPOSER_ADDRESS = config.optional(),
  MACHINE_ADDRESS = config.optional(),
  NAOH_SOURCE_SIDE = config.optional(),
  NAOH_BUS_SIDE = config.optional(),
  HCL_SOURCE_SIDE = config.optional(),
  HCL_HATCH_SIDE = config.optional(),
  TARGET_PH = 7.0,
  TOLERANCE_STEPS = 0,
  MAX_STEPS_PER_PASS = 250,
  ENABLE_FREQUENCY = config.optional(),
  REDSTONE_ADDRESS = config.optional(),
  POLL_INTERVAL = 1,
})

-- Item label (lowercase, exact), so Small / Tiny Piles are never picked: the
-- unit ignores them.
local NAOH_LABEL = "sodium hydroxide dust"
local isHcl = wl.fluidContaining("hydrochloric")

----------------------------------------------------------------- state ----

local itemT, naohSource, naohBus
local hclSource, hclHatch
local ph, naohStock

local function naohSlots(t, side)
  local list = {}
  for _, stack in ipairs(wl.stacks(t, side)) do
    if string.lower(stack.label) == NAOH_LABEL then
      list[#list + 1] = stack
    end
  end
  return list
end

local function naohCount(t, side)
  local total = 0
  for _, stack in ipairs(naohSlots(t, side)) do
    total = total + stack.size
  end
  return total
end

-- Transposer moving the dust. Default: the one of the HCl, unless only another
-- one sees NaOH.
local function findItemTransposer()
  if cfg.ITEM_TRANSPOSER_ADDRESS then
    return wl.proxy(cfg.ITEM_TRANSPOSER_ADDRESS)
  end
  local function total(t)
    local count = 0
    for side = 0, 5 do
      if wl.inventorySize(t, side) > 0 then
        count = count + naohCount(t, side)
      end
    end
    return count
  end
  local best, most = hclSource.t, total(hclSource.t)
  if most == 0 then
    for _, t in ipairs(wl.transposers()) do
      local count = total(t)
      if count > most then
        best, most = t, count
      end
    end
  end
  return best
end

-- The two inventory sides left: the one holding NaOH, and the other one.
local function detectNaoh(t, exclude)
  local sources, buses = {}, {}
  for side = 0, 5 do
    if not exclude[side] and wl.inventorySize(t, side) > 0 then
      if side == cfg.NAOH_SOURCE_SIDE or not cfg.NAOH_SOURCE_SIDE and side ~= cfg.NAOH_BUS_SIDE
        and naohCount(t, side) > 0 then
        sources[#sources + 1] = side
      else
        buses[#buses + 1] = side
      end
    end
  end
  local source, bus = cfg.NAOH_SOURCE_SIDE, cfg.NAOH_BUS_SIDE
  if not source then
    if #sources ~= 1 then
      error(string.format("%d candidates for the NaOH source, fill it or set NAOH_SOURCE_SIDE", #sources), 0)
    end
    source = sources[1]
  end
  if not bus then
    if #buses ~= 1 then
      error(string.format("%d candidates for the NaOH bus, set NAOH_BUS_SIDE", #buses), 0)
    end
    bus = buses[1]
  end
  return source, bus
end

local function setup()
  -- Fluids first: tanks are easier to tell apart, and their sides are then
  -- excluded from item detection (GT hatches also expose an inventory).
  local fluidT = wl.transposers(cfg.FLUID_TRANSPOSER_ADDRESS or cfg.ITEM_TRANSPOSER_ADDRESS)
  hclSource = wl.findSource(fluidT, "Hydrochloric Acid", isHcl, cfg.HCL_SOURCE_SIDE)
  hclHatch = cfg.HCL_HATCH_SIDE
    or wl.findHatch(hclSource.t, "HCl", nil, { [hclSource.side] = true }, "HCL_HATCH_SIDE")

  itemT = findItemTransposer()
  local exclude = {}
  if itemT.address == hclSource.t.address then
    exclude[hclSource.side], exclude[hclHatch] = true, true
  end
  naohSource, naohBus = detectNaoh(itemT, exclude)
  naohStock = naohCount(itemT, naohSource)
end

---------------------------------------------------------------- dosing ----

local function moveNaoh(count)
  local moved = 0
  for _, stack in ipairs(naohSlots(itemT, naohSource)) do
    local left = stack.size
    while left > 0 and moved < count do
      local n = itemT.transferItem(naohSource, naohBus, math.min(left, count - moved), stack.slot) or 0
      if n == 0 then
        return moved -- bus full
      end
      moved, left = moved + n, left - n
    end
  end
  return moved
end

local function readPh(cycle)
  return wl.number(wl.find(cycle.sensors(), { "ph_adjustment.ph" }, { "ph value" }, { "ph" }))
end

local function step(cycle)
  if cycle.new then
    naohStock = naohCount(itemT, naohSource)
  end
  local pendingNaoh = naohCount(itemT, naohBus)
  local pendingHcl = wl.fluidAmount(hclSource.t, hclHatch, isHcl)
  ph = readPh(cycle)
  if not ph then
    tui.alert("sensor", "cannot read pH, run `ph-neutralizer info`")
    return nil
  end
  tui.clearAlert("sensor")
  if pendingNaoh > 0 or pendingHcl > 0 then
    return nil
  end

  local steps = math.floor((cfg.TARGET_PH - ph) * 100 + 0.5)
  steps = math.max(-cfg.MAX_STEPS_PER_PASS, math.min(cfg.MAX_STEPS_PER_PASS, steps))
  if math.abs(steps) <= cfg.TOLERANCE_STEPS then
    return nil
  end

  return function()
    if steps > 0 then
      local moved = moveNaoh(steps)
      naohStock = naohCount(itemT, naohSource)
      if moved == 0 then
        tui.alert("naoh", "no NaOH dust moved (empty source or bus blocked)")
      else
        tui.clearAlert("naoh")
        tui.log("pH %.2f, +%d NaOH dust (wanted %d)", ph, moved, steps)
      end
    else
      wl.refreshSource(hclSource)
      local moved = wl.transferFluid(hclSource, hclHatch, -steps * 10)
      if moved == 0 then
        tui.alert("hcl", "no HCl moved (empty source or hatch blocked)")
      else
        tui.clearAlert("hcl")
        tui.log("pH %.2f, +%d L HCl (wanted %d)", ph, moved, -steps * 10)
      end
    end
  end
end

--------------------------------------------------------------- display ----

local function rows()
  local onTarget = ph and math.abs(ph - cfg.TARGET_PH) < 0.055
  return {
    { string.format("pH      %s (target %.2f)", ph and string.format("%.2f", ph) or "?", cfg.TARGET_PH),
      onTarget and tui.GREEN or tui.YELLOW },
    { string.format("NaOH    %s dust", tui.fmt(naohStock)),
      (naohStock or 0) < cfg.MAX_STEPS_PER_PASS and tui.RED or tui.WHITE },
    { string.format("HCl     %s L", tui.fmt(hclSource.amount)),
      hclSource.amount < cfg.MAX_STEPS_PER_PASS * 10 and tui.RED or tui.WHITE },
  }
end

wl.run({
  title = "pH Neutralization",
  tier = 4,
  machine = "purificationunitphadjustment",
  machineAddress = cfg.MACHINE_ADDRESS,
  enableFrequency = cfg.ENABLE_FREQUENCY,
  redstoneAddress = cfg.REDSTONE_ADDRESS,
  poll = cfg.POLL_INTERVAL,
  setup = setup,
  step = step,
  rows = rows,
  describe = function()
    return {
      string.format("NaOH: %s, bus: %s", wl.place(itemT, naohSource), sides[naohBus]),
      string.format("HCl: %s, hatch: %s", wl.place(hclSource.t, hclSource.side), sides[hclHatch]),
    }
  end,
  inspect = function(cycle)
    return { "parsed pH: " .. tostring(readPh(cycle)) }
  end,
}, ...)
