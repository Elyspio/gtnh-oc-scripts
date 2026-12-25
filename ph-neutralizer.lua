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
-- Run `ph-neutralizer info` to dump the controller sensor info (pH parsing
-- check) and the detected sides, then exit.

local component = require("component")
local computer = require("computer")
local sides = require("sides")

---------------------------------------------------------------- config ----

-- Component addresses (full or abbreviated). nil = the single one connected.
-- Set both transposer addresses if items and fluids use different transposers.
local ITEM_TRANSPOSER_ADDRESS = nil
local FLUID_TRANSPOSER_ADDRESS = nil
local MACHINE_ADDRESS = nil

-- Transposer sides (sides.north, sides.up, ...). nil = auto-detect.
local NAOH_SOURCE_SIDE = nil -- chest / ME interface holding NaOH dust
local NAOH_BUS_SIDE = nil    -- unit's alkaline input bus
local HCL_SOURCE_SIDE = nil  -- tank / ME interface holding HCl
local HCL_HATCH_SIDE = nil   -- unit's acid input hatch

-- Target and accepted error, in 0.01 pH steps. 0 = aim for exactly 7.00
-- (the machine accepts up to 5).
local TARGET_PH = 7.0
local TOLERANCE_STEPS = 0

-- Never dose more than this per pass (safety against a bad pH read).
-- 250 steps = 2.5 pH = the largest possible initial deviation.
local MAX_STEPS_PER_PASS = 250

local POLL_INTERVAL = 1 -- seconds; the unit consumes every 20 ticks

-- Item label (lowercase, exact) and fluid pattern (lowercase, substring).
-- Exact label so Small / Tiny Piles are never picked: the unit ignores them.
local NAOH_LABEL = "sodium hydroxide dust"
local HCL_PATTERN = "hydrochloric"

--------------------------------------------------------------- helpers ----

local args = { ... }
local INFO_MODE = args[1] == "info"

local function log(fmt, ...)
  print(string.format("[%7.1f] " .. fmt, computer.uptime(), ...))
end

local function proxy(kind, address)
  if address then
    return component.proxy(component.get(address))
  end
  if not component.isAvailable(kind) then
    error("no " .. kind .. " component connected", 0)
  end
  return component.getPrimary(kind)
end

local function isNaoh(stack)
  return stack ~= nil and (stack.size or 0) > 0
    and string.lower(tostring(stack.label or "")) == NAOH_LABEL
end

local function isHcl(fluid)
  if not fluid or not fluid.amount or fluid.amount <= 0 then
    return false
  end
  local name = string.lower(tostring(fluid.name or ""))
  local label = string.lower(tostring(fluid.label or ""))
  return name:find(HCL_PATTERN, 1, true) ~= nil or label:find(HCL_PATTERN, 1, true) ~= nil
end

local function hasInventory(t, side)
  local size = t.getInventorySize(side)
  return type(size) == "number" and size > 0
end

local function hasTank(t, side)
  local count = t.getTankCount(side)
  return type(count) == "number" and count > 0
end

-- { {slot = n, size = k}, ... } of NaOH stacks on a side.
local function naohSlots(t, side)
  local slots = {}
  if not hasInventory(t, side) then
    return slots
  end
  for slot = 1, t.getInventorySize(side) do
    local stack = t.getStackInSlot(side, slot)
    if isNaoh(stack) then
      slots[#slots + 1] = { slot = slot, size = stack.size }
    end
  end
  return slots
end

local function naohCount(t, side)
  local total = 0
  for _, s in ipairs(naohSlots(t, side)) do
    total = total + s.size
  end
  return total
end

local function hclAmount(t, side)
  local total = 0
  if not hasTank(t, side) then
    return 0
  end
  for tank = 1, t.getTankCount(side) do
    local info = t.getFluidInTank(side, tank)
    if isHcl(info) then
      total = total + info.amount
    end
  end
  return total
end

-- Picks the side matching `isSource` and the single other candidate side.
local function detectPair(t, what, source, sink, isSource, isCandidate, exclude)
  if source and sink then
    return source, sink
  end
  local sources, sinks = {}, {}
  for side = 0, 5 do
    if not exclude[side] and side ~= source and side ~= sink and isCandidate(t, side) then
      if isSource(t, side) then
        sources[#sources + 1] = side
      else
        sinks[#sinks + 1] = side
      end
    end
  end
  if not source then
    if #sources ~= 1 then
      error(string.format("cannot auto-detect %s source side (%d candidates), set it in the config",
        what, #sources), 0)
    end
    source = sources[1]
  end
  if not sink then
    if #sinks ~= 1 then
      error(string.format("cannot auto-detect %s sink side (%d candidates), set it in the config",
        what, #sinks), 0)
    end
    sink = sinks[1]
  end
  return source, sink
end

------------------------------------------------------------ pH reading ----

local SECTION = "\194\167" -- the Minecraft formatting char, UTF-8 encoded

local function stripFormatting(s)
  return (s:gsub(SECTION .. ".", ""))
end

-- The controller adds one info line holding the pH key and the value in
-- yellow ("<sec>e7.23"). Take the last line mentioning "ph" with a yellow
-- number; fall back to the last number on the last line mentioning "ph".
local function readPh(machine)
  local info = machine.getSensorInformation() or {}
  local found
  for _, line in ipairs(info) do
    line = tostring(line)
    if string.lower(stripFormatting(line)):find("ph", 1, true) then
      local value = line:match(SECTION .. "e%s*(%d+%.?%d*)")
      if not value then
        for n in stripFormatting(line):gmatch("(%d+%.?%d*)") do
          value = n
        end
      end
      if value then
        found = tonumber(value)
      end
    end
  end
  return found
end

------------------------------------------------------------------ dosing ----

local function moveNaoh(t, source, bus, count)
  local moved = 0
  for _, s in ipairs(naohSlots(t, source)) do
    if moved >= count then
      break
    end
    local want = math.min(s.size, count - moved)
    local n = t.transferItem(source, bus, want, s.slot) or 0
    moved = moved + n
    if n < want then
      break -- bus full
    end
  end
  return moved
end

local function moveHcl(t, source, hatch, amount)
  local ok, moved = t.transferFluid(source, hatch, amount)
  if not ok then
    return 0
  end
  return moved or 0
end

------------------------------------------------------------------ main ----

local itemT = proxy("transposer", ITEM_TRANSPOSER_ADDRESS)
local fluidT = FLUID_TRANSPOSER_ADDRESS and proxy("transposer", FLUID_TRANSPOSER_ADDRESS) or itemT
local machine = proxy("gt_machine", MACHINE_ADDRESS)
local sameTransposer = itemT.address == fluidT.address

-- Fluids first: tanks are easier to tell apart, and their sides are then
-- excluded from item detection (GT hatches also expose an inventory).
local hclSource, hclHatch = detectPair(fluidT, "HCl", HCL_SOURCE_SIDE, HCL_HATCH_SIDE,
  function(t, side) return hclAmount(t, side) > 0 end, hasTank, {})

local itemExclude = {}
if sameTransposer then
  itemExclude[hclSource], itemExclude[hclHatch] = true, true
end
local naohSource, naohBus = detectPair(itemT, "NaOH", NAOH_SOURCE_SIDE, NAOH_BUS_SIDE,
  function(t, side) return naohCount(t, side) > 0 end, hasInventory, itemExclude)

log("machine: %s", tostring(machine.getName()))
log("NaOH: %s -> %s, HCl: %s -> %s",
  sides[naohSource], sides[naohBus], sides[hclSource], sides[hclHatch])

if INFO_MODE then
  print("sensor information:")
  for i, line in ipairs(machine.getSensorInformation() or {}) do
    print(string.format("  %2d: %s", i, stripFormatting(tostring(line))))
  end
  print("parsed pH: " .. tostring(readPh(machine)))
  return
end

if not readPh(machine) then
  error("cannot read pH from the controller, run `ph-neutralizer info`", 0)
end

local lastPh, lastStock

while true do
  local running = machine.getWorkMaxProgress() > 0
  local pendingNaoh = naohCount(itemT, naohBus)
  local pendingHcl = hclAmount(fluidT, hclHatch)

  if running and pendingNaoh == 0 and pendingHcl == 0 then
    local ph = readPh(machine)
    if not ph then
      log("WARNING: cannot read pH, retrying")
    else
      local steps = math.floor((TARGET_PH - ph) * 100 + 0.5)
      steps = math.max(-MAX_STEPS_PER_PASS, math.min(MAX_STEPS_PER_PASS, steps))

      if math.abs(steps) <= TOLERANCE_STEPS then
        if ph ~= lastPh then
          log("pH %.2f, on target", ph)
        end
      elseif steps > 0 then
        local moved = moveNaoh(itemT, naohSource, naohBus, steps)
        log("pH %.2f, +%d NaOH dust (wanted %d)", ph, moved, steps)
        if moved == 0 and lastStock ~= "naoh" then
          log("WARNING: no NaOH dust moved (empty source or bus blocked)")
          computer.beep(1000, 0.3)
        end
        lastStock = moved == 0 and "naoh" or nil
      else
        local amount = -steps * 10
        local moved = moveHcl(fluidT, hclSource, hclHatch, amount)
        log("pH %.2f, +%d L HCl (wanted %d)", ph, moved, amount)
        if moved == 0 and lastStock ~= "hcl" then
          log("WARNING: no HCl moved (empty source or hatch blocked)")
          computer.beep(1000, 0.3)
        end
        lastStock = moved == 0 and "hcl" or nil
      end
      lastPh = ph
    end
  end

  os.sleep(POLL_INTERVAL)
end
