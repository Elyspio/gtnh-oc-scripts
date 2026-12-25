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
-- Run `plasma-heater info` to dump the controller sensor info (temperature
-- parsing check) and the detected sides, then exit.

local component = require("component")
local computer = require("computer")
local sides = require("sides")

---------------------------------------------------------------- config ----

-- Component addresses (full or abbreviated). nil = auto-detect: the
-- transposer that sees the fluid source.
local PLASMA_TRANSPOSER_ADDRESS = nil
local COOLANT_TRANSPOSER_ADDRESS = nil
local MACHINE_ADDRESS = nil

-- Transposer sides (sides.north, sides.up, ...). nil = auto-detect.
-- Must be set when one transposer touches both (empty) hatches.
local PLASMA_SOURCE_SIDE = nil  -- tank / ME interface holding Helium Plasma
local PLASMA_HATCH_SIDE = nil   -- unit's plasma input hatch (chamber)
local COOLANT_SOURCE_SIDE = nil -- tank / ME interface holding Super Coolant
local COOLANT_HATCH_SIDE = nil  -- unit's coolant input hatch (tower)

-- Stop starting new cycles once this many are done (3 = 99%, 4 = 100% but
-- a 4th cycle does not fit in 120 s).
local MAX_CYCLES = 4

-- Seconds of slack added to the time a phase needs before starting it near
-- the end of the recipe (a phase that cannot finish only wastes fluid).
local TIME_MARGIN = 2

-- Wireless redstone (WR-CBE) frequency gating the unit: the controller is
-- allowed to work only while this frequency is ON. Needs a tier 2 redstone
-- card. nil = never touch the controller's work state.
local ENABLE_FREQUENCY = 5
local REDSTONE_ADDRESS = nil

local POLL_INTERVAL = 0.25 -- seconds; the unit drains every 20 ticks

------------------------------------------------------------- constants ----

local HEATING_POINT = 10000
local PLASMA_K_PER_L = 100
local COOLANT_K_PER_L = 5
local PLASMA_L_PER_S = 10
local COOLANT_L_PER_S = 100

--------------------------------------------------------------- helpers ----

local args = { ... }
local INFO_MODE = args[1] == "info"

local function log(fmt, ...)
  print(string.format("[%7.1f] " .. fmt, computer.uptime(), ...))
end

local function proxyOf(kind, address)
  if address then
    return component.proxy(component.get(address))
  end
  if not component.isAvailable(kind) then
    error("no " .. kind .. " component connected", 0)
  end
  return component.getPrimary(kind)
end

local function normalize(s)
  return (string.lower(tostring(s or "")):gsub("[^%a]", ""))
end

local function isPlasma(fluid)
  local n, l = normalize(fluid.name), normalize(fluid.label)
  return (n:find("helium", 1, true) and n:find("plasma", 1, true))
    or (l:find("helium", 1, true) and l:find("plasma", 1, true))
end

local function isCoolant(fluid)
  return normalize(fluid.name):find("supercoolant", 1, true) ~= nil
    or normalize(fluid.label):find("supercoolant", 1, true) ~= nil
end

local function hasTank(t, side)
  local count = t.getTankCount(side)
  return type(count) == "number" and count > 0
end

-- Total amount of fluids matching `match` on a side.
local function amountOf(t, side, match)
  if not hasTank(t, side) then
    return 0
  end
  local total = 0
  for tank = 1, t.getTankCount(side) do
    local info = t.getFluidInTank(side, tank)
    if info and info.amount and info.amount > 0 and match(info) then
      total = total + info.amount
    end
  end
  return total
end

------------------------------------------------------------- detection ----

local function transposers(address)
  if address then
    return { proxyOf("transposer", address) }
  end
  local list = {}
  for addr in component.list("transposer") do
    list[#list + 1] = component.proxy(addr)
  end
  if #list == 0 then
    error("no transposer component connected", 0)
  end
  return list
end

-- Source = side holding the most of the fluid.
local function findSource(list, match, side)
  local best, bestSide, bestAmount = nil, nil, 0
  for _, t in ipairs(list) do
    for s = 0, 5 do
      if side == nil or s == side then
        local amount = amountOf(t, s, match)
        if amount > bestAmount then
          best, bestSide, bestAmount = t, s, amount
        end
      end
    end
  end
  return best, bestSide
end

-- Hatch = the other tank side of the transposer. Prefers a side already
-- holding the fluid; fails when ambiguous.
local function findHatch(t, what, match, exclude)
  local candidates, holding = {}, {}
  for s = 0, 5 do
    if not exclude[s] and hasTank(t, s) then
      candidates[#candidates + 1] = s
      if amountOf(t, s, match) > 0 then
        holding[#holding + 1] = s
      end
    end
  end
  if #holding == 1 then
    return holding[1]
  end
  if #candidates == 1 then
    return candidates[1]
  end
  error(string.format("cannot auto-detect %s hatch side (%d candidates), set it in the config",
    what, #candidates), 0)
end

local function sameAddress(a, b)
  return a ~= nil and b ~= nil and a.address == b.address
end

local plasmaT, plasmaSource = findSource(transposers(PLASMA_TRANSPOSER_ADDRESS),
  isPlasma, PLASMA_SOURCE_SIDE)
if not plasmaT then
  error("no Helium Plasma found on any transposer side, fill the source or set PLASMA_SOURCE_SIDE", 0)
end
local coolantT, coolantSource = findSource(transposers(COOLANT_TRANSPOSER_ADDRESS),
  isCoolant, COOLANT_SOURCE_SIDE)
if not coolantT then
  error("no Super Coolant found on any transposer side, fill the source or set COOLANT_SOURCE_SIDE", 0)
end

local shared = sameAddress(plasmaT, coolantT)
local plasmaHatch = PLASMA_HATCH_SIDE
local coolantHatch = COOLANT_HATCH_SIDE

local function excludeFor(t)
  local ex = {}
  if sameAddress(t, plasmaT) then ex[plasmaSource] = true end
  if sameAddress(t, coolantT) then ex[coolantSource] = true end
  if shared then
    if plasmaHatch then ex[plasmaHatch] = true end
    if coolantHatch then ex[coolantHatch] = true end
  end
  return ex
end

if not plasmaHatch then
  plasmaHatch = findHatch(plasmaT, "plasma", isPlasma, excludeFor(plasmaT))
end
if not coolantHatch then
  coolantHatch = findHatch(coolantT, "coolant", isCoolant, excludeFor(coolantT))
end
if shared and plasmaHatch == coolantHatch then
  error("plasma and coolant hatch resolved to the same side, set them in the config", 0)
end

local machine = proxyOf("gt_machine", MACHINE_ADDRESS)

local redstone
if ENABLE_FREQUENCY then
  redstone = proxyOf("redstone", REDSTONE_ADDRESS)
  if not redstone.setWirelessFrequency then
    error("redstone component has no wireless support (tier 2 card + WR-CBE needed)", 0)
  end
  redstone.setWirelessFrequency(ENABLE_FREQUENCY)
end

-- true / false, or nil when gating is disabled.
local function enableSignal()
  if not redstone then
    return nil
  end
  local v = redstone.getWirelessInput()
  return v == true or (type(v) == "number" and v > 0)
end

--------------------------------------------------------- sensor reading ----

local SECTION = "\194\167" -- the Minecraft formatting char, UTF-8 encoded

local function stripFormatting(s)
  return (s:gsub(SECTION .. ".", ""))
end

-- Value of the info line whose text contains all `keys`: the yellow number
-- ("<sec>e1234"), else the last number on the line.
local function readValue(info, keys)
  local found
  for _, line in ipairs(info) do
    line = tostring(line)
    local plain = string.lower(stripFormatting(line))
    local ok = true
    for _, key in ipairs(keys) do
      if not plain:find(key, 1, true) then
        ok = false
        break
      end
    end
    if ok then
      local value = line:match(SECTION .. "e%s*(%d+)")
      if not value then
        for n in stripFormatting(line):gmatch("(%d+)") do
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

local function readSensors()
  local info = machine.getSensorInformation() or {}
  return readValue(info, { "temperature" }), readValue(info, { "heating", "cycle" })
end

------------------------------------------------------------------ dosing ----

local function move(t, source, sink, amount)
  if amount <= 0 then
    return 0
  end
  local ok, moved = t.transferFluid(source, sink, amount)
  if not ok then
    return 0
  end
  return moved or 0
end

------------------------------------------------------------------ main ----

log("machine: %s", tostring(machine.getName()))
log("plasma: %s -> %s (%s), coolant: %s -> %s (%s)",
  sides[plasmaSource], sides[plasmaHatch], plasmaT.address:sub(1, 8),
  sides[coolantSource], sides[coolantHatch], coolantT.address:sub(1, 8))
if redstone then
  log("enable: wireless frequency %d, currently %s", ENABLE_FREQUENCY,
    enableSignal() and "ON" or "OFF")
end

if INFO_MODE then
  print("sensor information:")
  for i, line in ipairs(machine.getSensorInformation() or {}) do
    print(string.format("  %2d: %s", i, stripFormatting(tostring(line))))
  end
  local temp, cycles = readSensors()
  print("parsed temperature: " .. tostring(temp) .. ", cycles: " .. tostring(cycles))
  return
end

if readSensors() == nil then
  error("cannot read temperature from the controller, run `plasma-heater info`", 0)
end

local phase          -- "heating" | "cooling" | nil (unknown)
local lastProgress = -1
local lastCycles
local warned = {}

local function warnOnce(key, fmt, ...)
  if not warned[key] then
    log("WARNING: " .. fmt, ...)
    computer.beep(1000, 0.3)
    warned[key] = true
  end
end

local lastEnabled

while true do
  -- Gate the controller on the wireless signal. A running recipe still
  -- finishes (and keeps being dosed) after the signal turns OFF.
  local enabled = enableSignal()
  if enabled ~= nil and enabled ~= lastEnabled then
    machine.setWorkAllowed(enabled)
    log("frequency %d %s: controller %s", ENABLE_FREQUENCY,
      enabled and "ON" or "OFF", enabled and "enabled" or "disabled")
    lastEnabled = enabled
  end

  local maxProgress = machine.getWorkMaxProgress() or 0
  local progress = machine.getWorkProgress() or 0

  if maxProgress > 0 then
    if progress < lastProgress or lastProgress < 0 and progress < 40 then
      phase = "heating"
      log("recipe started")
    end
    lastProgress = progress

    local pendingPlasma = amountOf(plasmaT, plasmaHatch, isPlasma)
    local pendingCoolant = amountOf(coolantT, coolantHatch, isCoolant)

    if pendingPlasma == 0 and pendingCoolant == 0 then
      local temp, cycles = readSensors()
      if not temp then
        log("WARNING: cannot read temperature, retrying")
      else
        if cycles and cycles ~= lastCycles then
          log("cycles completed: %d (%d%%)", cycles, cycles * 33)
          lastCycles = cycles
        end

        -- The machine switches to cooling at >= 10000K and back to heating
        -- at 0K. In between (e.g. after a reboot), assume cooling: bringing
        -- the unit to 0K is always safe.
        if temp >= HEATING_POINT then
          phase = "cooling"
        elseif temp == 0 then
          phase = "heating"
        elseif phase == nil then
          phase = "cooling"
        end

        local remaining = (maxProgress - progress) / 20

        if phase == "heating" then
          local need = math.ceil((HEATING_POINT - temp) / PLASMA_K_PER_L)
          local duration = need / PLASMA_L_PER_S + HEATING_POINT / COOLANT_K_PER_L / COOLANT_L_PER_S
          if (cycles or 0) >= MAX_CYCLES then
            -- done for this recipe
          elseif remaining < duration + TIME_MARGIN then
            -- a cycle cannot complete before the recipe ends
          else
            local moved = move(plasmaT, plasmaSource, plasmaHatch, need)
            log("%dK, heating: +%d L plasma (wanted %d)", temp, moved, need)
            if moved == 0 then
              warnOnce("plasma", "no plasma moved (empty source or hatch blocked)")
            else
              warned.plasma = nil
            end
          end
        else
          local need = math.ceil(temp / COOLANT_K_PER_L)
          if temp > 0 and remaining >= need / COOLANT_L_PER_S + TIME_MARGIN then
            local moved = move(coolantT, coolantSource, coolantHatch, need)
            log("%dK, cooling: +%d L coolant (wanted %d)", temp, moved, need)
            if moved == 0 then
              warnOnce("coolant", "no coolant moved (empty source or hatch blocked)")
            else
              warned.coolant = nil
            end
          end
        end
      end
    end
  elseif lastProgress >= 0 then
    lastProgress = -1
    lastCycles = nil
    log("recipe ended")
  end

  os.sleep(POLL_INTERVAL)
end
