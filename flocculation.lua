-- flocculation.lua
-- Feeds exactly INJECT_AMOUNT L of Polyaluminium Chloride into a Flocculation
-- Purification Unit (GT5U) once per 120 s purification cycle.
--
-- The FPU drains its input hatch every second while running and sums what it
-- drained over the whole cycle; any amount that is not a multiple of 100 000 L
-- is penalised. So we inject once, right after a new cycle starts, and never
-- twice in the same cycle.
--
-- Setup: transposer touching the PAC buffer tank and the FPU input hatch,
-- adapter touching the FPU controller (gt_machine, from Computronics).

local component = require("component")
local computer = require("computer")
local sides = require("sides")

---------------------------------------------------------------- config ----

-- Amount injected per cycle. 900k = 10 % base + 9 x 10 % = 100 % success.
local INJECT_AMOUNT = 900000

-- Transposer sides (sides.north, sides.up, ...). nil = auto-detect.
local SOURCE_SIDE = nil -- PAC buffer tank
local HATCH_SIDE = nil  -- FPU input hatch

-- Component addresses. nil = the single one connected.
local TRANSPOSER_ADDRESS = nil
local MACHINE_ADDRESS = nil

-- Only inject if the cycle is younger than this (ticks). Guards against
-- server lag or a slow poll making us inject late in a cycle.
local MAX_INJECT_PROGRESS = 10 * 20

local POLL_INTERVAL = 1 -- seconds

-- Matched (lowercase, substring) against the fluid name and label.
local PAC_PATTERN = "polyaluminium"

--------------------------------------------------------------- helpers ----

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

local function isPac(fluid)
  if not fluid or not fluid.amount or fluid.amount <= 0 then
    return false
  end
  local name = string.lower(tostring(fluid.name or ""))
  local label = string.lower(tostring(fluid.label or ""))
  return name:find(PAC_PATTERN, 1, true) ~= nil or label:find(PAC_PATTERN, 1, true) ~= nil
end

-- Returns the list of tank infos on a side, or nil if there is no tank.
local function tanks(transposer, side)
  local count = transposer.getTankCount(side)
  if type(count) ~= "number" or count == 0 then
    return nil
  end
  local infos = {}
  for tank = 1, count do
    infos[#infos + 1] = transposer.getFluidInTank(side, tank)
  end
  return infos
end

local function pacAmount(transposer, side)
  local total = 0
  for _, info in ipairs(tanks(transposer, side) or {}) do
    if isPac(info) then
      total = total + info.amount
    end
  end
  return total
end

local function maxCapacity(transposer, side)
  local best = 0
  for _, info in ipairs(tanks(transposer, side) or {}) do
    best = math.max(best, info.capacity or 0)
  end
  return best
end

local function detectSides(transposer)
  local source, hatch = SOURCE_SIDE, HATCH_SIDE
  if source and hatch then
    return source, hatch
  end

  local withPac, otherTanks = {}, {}
  for side = 0, 5 do
    if side ~= source and side ~= hatch and tanks(transposer, side) then
      if pacAmount(transposer, side) > 0 then
        withPac[#withPac + 1] = side
      else
        otherTanks[#otherTanks + 1] = side
      end
    end
  end

  if not source then
    if #withPac ~= 1 then
      error("cannot auto-detect SOURCE_SIDE (" .. #withPac
        .. " sides hold PAC), set it in the config", 0)
    end
    source = withPac[1]
  end
  if not hatch then
    if #otherTanks ~= 1 then
      error("cannot auto-detect HATCH_SIDE (" .. #otherTanks
        .. " candidate tanks), set it in the config", 0)
    end
    hatch = otherTanks[1]
  end
  return source, hatch
end

------------------------------------------------------------------ main ----

local transposer = proxy("transposer", TRANSPOSER_ADDRESS)
local machine = proxy("gt_machine", MACHINE_ADDRESS)

local sourceSide, hatchSide = detectSides(transposer)
log("machine: %s", tostring(machine.getName()))
log("source tank: %s, input hatch: %s", sides[sourceSide], sides[hatchSide])

local hatchCapacity = maxCapacity(transposer, hatchSide)
if hatchCapacity < INJECT_AMOUNT then
  error(string.format("input hatch holds %d L, need %d L (use a ZPM+ hatch)",
    hatchCapacity, INJECT_AMOUNT), 0)
end

local function inject(progress)
  if progress > MAX_INJECT_PROGRESS then
    log("new cycle detected late (%d ticks in), skipping", progress)
    return
  end

  local inHatch = pacAmount(transposer, hatchSide)
  if inHatch > 0 then
    log("WARNING: %d L of PAC already in hatch, skipping to avoid overflow", inHatch)
    return
  end

  local stock = pacAmount(transposer, sourceSide)
  if stock < INJECT_AMOUNT then
    log("stock %d L < %d L, skipping cycle (10 %% success)", stock, INJECT_AMOUNT)
    return
  end

  -- Fluid moves instantly; the call then blocks ~amount/16000 s.
  local ok, moved = transposer.transferFluid(sourceSide, hatchSide, INJECT_AMOUNT)
  if ok and moved == INJECT_AMOUNT then
    log("injected %d L (stock left: %d L)", moved, stock - moved)
  else
    log("ERROR: transfer moved %s L instead of %d L (%s)",
      tostring(moved), INJECT_AMOUNT, tostring(ok))
    computer.beep(1000, 0.5)
  end
end

-- Snapshot taken at boot: we only act on a cycle start we actually observe,
-- so a reboot mid-cycle waits for the next one.
local lastProgress = machine.getWorkProgress()
local lastMax = machine.getWorkMaxProgress()
if lastMax > 0 then
  log("cycle already running (%d/%d), waiting for the next one", lastProgress, lastMax)
else
  log("machine idle, waiting for a cycle")
end

while true do
  local progress = machine.getWorkProgress()
  local max = machine.getWorkMaxProgress()

  local newCycle = max > 0 and (lastMax == 0 or progress < lastProgress)
  if newCycle then
    inject(progress)
    -- inject() may block for ~1 min, refresh before comparing again
    progress = machine.getWorkProgress()
    max = machine.getWorkMaxProgress()
  end

  lastProgress, lastMax = progress, max
  os.sleep(POLL_INTERVAL)
end
