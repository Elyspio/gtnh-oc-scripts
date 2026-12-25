-- degasser.lua
-- Feeds a Residual Decontaminant Degasser Purification Unit (GT5U, water
-- tier 7) with the fluids requested by its control signal.
--
-- Mechanics (MTEPurificationUnitDegasser):
--   - each recipe draws a 4-bit control signal:
--       bit 1: inert gas, chosen by bits 2-3 read as a number: 0 = 10 000 L
--              Helium, 1 = 7 500 L Neon, 2 = 5 000 L Krypton, 3 = 2 500 L Xenon;
--       bit 2: 1 440 L of one Molten Superconductor Base (UV x1, UHV x1.25,
--              UEV x1.5, UIV x1.75, UMV x2 output);
--       bit 3: 4 608 L Molten Neutronium;
--       bit 4: insert nothing, whatever the other bits;
--       no bit: 10 000 L Super Coolant;
--   - every 20 ticks the unit drains all these fluids from its input hatches
--     and sums them over the recipe;
--   - success is 100% if the sums match exactly, 0% otherwise. Any fluid that
--     was not requested fails the recipe.
--
-- Loop: the controller sensors give the signal and the sums, so each pass
-- only adds what is still missing (requested - inserted - pending in the
-- hatches). Partial transfers and reboots mid-recipe are therefore safe, and
-- the Control Hatch redstone signal is not needed.
--
-- Setup: transposer(s) touching the fluid sources and the front face of an
-- input hatch of the unit (one hatch per transposer); adapter touching the
-- unit controller.
--
-- Usage: degasser [headless | info]. Settings: degasser.cfg.

local computer = require("computer")
local config = require("config")
local tui = require("tui")
local wl = require("waterline")

---------------------------------------------------------------- config ----

-- Defaults, overridden by degasser.cfg (documented in degasser.cfg.example).
local cfg = config.load("degasser", {
  TRANSPOSER_ADDRESSES = config.optional(),
  MACHINE_ADDRESS = config.optional(),
  HATCH_SIDES = config.optional(),
  SUPERCONDUCTORS = { "UMV", "UIV", "UEV", "UHV", "UV" },
  TIME_MARGIN = 10,
  ENABLE_FREQUENCY = config.optional(),
  REDSTONE_ADDRESS = config.optional(),
  POLL_INTERVAL = 0.5,
  STOCK_INTERVAL = 10,
})

--------------------------------------------------------------- recipes ----

local GASES = { [0] = "helium", "neon", "krypton", "xenon" }

local FLUIDS = {
  helium = { label = "Helium", amount = 10000, match = wl.fluidNamed("helium") },
  neon = { label = "Neon", amount = 7500, match = wl.fluidNamed("neon") },
  krypton = { label = "Krypton", amount = 5000, match = wl.fluidNamed("krypton") },
  xenon = { label = "Xenon", amount = 2500, match = wl.fluidNamed("xenon") },
  neutronium = { label = "Neutronium", amount = 4608, match = wl.fluidNamed("molten.neutronium") },
  coolant = { label = "Super Coolant", amount = 10000, match = wl.fluidNamed("supercoolant") },
}
local ORDER = { "helium", "neon", "krypton", "xenon", "neutronium", "coolant" }

-- All tiers are recognized, even those not allowed by SUPERCONDUCTORS.
for _, tier in ipairs({ "UV", "UHV", "UEV", "UIV", "UMV" }) do
  local key = "sc" .. tier
  FLUIDS[key] = {
    label = "SC Base " .. tier, amount = 1440, superconductor = true,
    match = wl.fluidNamed(
      "Molten Superconductor Base " .. tier,
      "molten.superconductor" .. tier .. "base",
      "molten.longasssuperconductornamefor" .. tier .. "wire"),
  }
  ORDER[#ORDER + 1] = key
end

for _, tier in ipairs(cfg.SUPERCONDUCTORS) do
  if not FLUIDS["sc" .. tostring(tier)] then
    error("degasser.cfg: unknown superconductor '" .. tostring(tier) .. "'", 0)
  end
end

local function identify(fluid)
  for _, key in ipairs(ORDER) do
    if FLUIDS[key].match(fluid) then
      return key
    end
  end
  return nil
end

-- Signal (0-15) -> list of keys; "sc" stands for any superconductor base.
local function decode(signal)
  local function bit(n)
    return math.floor(signal / 2 ^ n) % 2 == 1
  end
  if signal == 0 then
    return { "coolant" }
  elseif bit(3) then
    return {}
  end
  local list = {}
  if bit(0) then
    list[#list + 1] = GASES[math.floor(signal / 2) % 4]
  end
  if bit(1) then
    list[#list + 1] = "sc"
  end
  if bit(2) then
    list[#list + 1] = "neutronium"
  end
  return list
end

----------------------------------------------------------------- state ----

local links = {}       -- { t, hatch }, one per transposer
local sources = {}     -- fluid key -> source, with link
local stockTime = 0
local signal, signalText, multiplier
local wanted = {}      -- fluid key -> amount
local inserted = {}    -- fluid key -> amount
local verdict = "waiting"
local failure = nil

local function scanSources()
  sources = {}
  for _, link in ipairs(links) do
    for side = 0, 5 do
      if side ~= link.hatch then
        local infos = wl.tanks(link.t, side) or {}
        for tank, info in ipairs(infos) do
          local amount = info.amount or 0
          local key = amount > 0 and identify(info)
          if key and (not sources[key] or sources[key].amount < amount) then
            sources[key] = { t = link.t, side = side, tank = tank, multi = #infos > 1,
              amount = amount, match = FLUIDS[key].match, link = link }
          end
        end
      end
    end
  end
  stockTime = computer.uptime()
end

local function holdsKnownFluid(t, side)
  for _, info in ipairs(wl.tanks(t, side) or {}) do
    if (info.amount or 0) > 0 and identify(info) then
      return true
    end
  end
  return false
end

local function configuredHatch(t)
  for address, side in pairs(cfg.HATCH_SIDES or {}) do
    if t.address:sub(1, #address) == address then
      return side
    end
  end
  return nil
end

local function setup()
  links = {}
  for _, t in ipairs(wl.transposers(cfg.TRANSPOSER_ADDRESSES)) do
    local hatch = configuredHatch(t)
    local known, count = {}, 0
    for side = 0, 5 do
      if side ~= hatch and holdsKnownFluid(t, side) then
        known[side] = true
        count = count + 1
      end
    end
    if count > 0 then
      hatch = hatch or wl.findHatch(t, "input", nil, known, "HATCH_SIDES")
    end
    if hatch then
      links[#links + 1] = { t = t, hatch = hatch }
    end
  end
  if #links == 0 then
    error("no transposer touches a degasser fluid, fill the sources or set HATCH_SIDES", 0)
  end
  scanSources()
end

---------------------------------------------------------------- dosing ----

local function pickSuperconductor(pending)
  for _, key in ipairs(ORDER) do
    if FLUIDS[key].superconductor and ((inserted[key] or 0) > 0 or (pending[key] or 0) > 0) then
      return key -- one type per recipe: finish the one already started
    end
  end
  local fallback
  for _, tier in ipairs(cfg.SUPERCONDUCTORS) do
    local key = "sc" .. tier
    if sources[key] then
      if sources[key].amount >= FLUIDS[key].amount then
        return key
      end
      fallback = fallback or key
    end
  end
  return fallback or "sc" .. (cfg.SUPERCONDUCTORS[#cfg.SUPERCONDUCTORS] or "UV")
end

-- Fluids waiting in the hatches: total per key, and content of each occupied
-- hatch (link index -> label).
local function readPending()
  local pending, occupied = {}, {}
  for i, link in ipairs(links) do
    for _, info in ipairs(wl.tanks(link.t, link.hatch) or {}) do
      if (info.amount or 0) > 0 then
        local key = identify(info)
        occupied[i] = key and FLUIDS[key].label or tostring(info.label or info.name)
        if key then
          pending[key] = (pending[key] or 0) + info.amount
        else
          tui.alert("foreign", "input hatch holds %s, use a dedicated hatch", occupied[i])
        end
      end
    end
  end
  return pending, occupied
end

local function readSensors(lines)
  local line = wl.find(lines, { "control_signal" }, { "control signal" })
  signalText = line and line:match("\194\167%x([01]+)")
  signal = signalText and tonumber(signalText, 2)
  multiplier = wl.number(wl.find(lines, { "output_multiplier" }, { "output multiplier" }))

  inserted = {}
  local unknown
  for _, l in ipairs(lines) do
    l = tostring(l)
    if wl.find({ l }, { "fluid_inserted" }, { "fluid inserted" }) then
      -- "...<sec>e1440L Molten X", or encoded "...\\<sec>e1440\\Molten X"
      local amount, rest = l:match("\194\167%x(%d+)(.*)$")
      local label = wl.strip(rest or ""):gsub("^L%s+", ""):gsub("^\\+", "")
      local key = identify({ label = label })
      if key then
        inserted[key] = (inserted[key] or 0) + tonumber(amount)
      else
        unknown = label
      end
    end
  end
  return unknown
end

local function dose(missing, pending, occupied)
  -- Nothing is worth inserting if one of the fluids cannot be completed:
  -- check them all before the first dose, then finish what is started.
  if next(inserted) == nil and next(pending) == nil then
    scanSources()
    local short = {}
    for _, m in ipairs(missing) do
      local stock = sources[m.key] and sources[m.key].amount or 0
      if stock < m.amount then
        short[#short + 1] = string.format("%s (%s / %s L)", FLUIDS[m.key].label,
          tui.fmt(stock), tui.fmt(m.amount))
      end
    end
    if #short > 0 then
      verdict = "SHORT"
      tui.alert("short", "not enough %s, nothing inserted", table.concat(short, ", "))
      return
    end
    tui.clearAlert("short")
  end

  for _, m in ipairs(missing) do
    local source = sources[m.key]
    if not source or wl.refreshSource(source) == 0 then
      tui.alert("short", "%s ran out, %s L missing", FLUIDS[m.key].label, tui.fmt(m.amount))
    else
      local index
      for i, link in ipairs(links) do
        if link == source.link then
          index = i
        end
      end
      -- A hatch holds one fluid; the unit empties it every second.
      if not occupied[index] then
        local moved = wl.transferFluid(source, source.link.hatch, m.amount)
        if moved > 0 then
          occupied[index] = FLUIDS[m.key].label
          tui.clearAlert("blocked")
          tui.log("signal %s: +%s L %s (wanted %s)", signalText, tui.fmt(moved),
            FLUIDS[m.key].label, tui.fmt(m.amount))
        else
          tui.alert("blocked", "no %s moved (hatch blocked, or not its front face?)", FLUIDS[m.key].label)
        end
      end
    end
  end
end

-- Pending is read before the sensors: a fluid drained in between is counted
-- twice (dose delayed by one pass), never missed (double dose).
local function observe(cycle)
  local pending, occupied = readPending()
  local unknown = readSensors(cycle.sensors())
  wanted, failure = {}, nil
  local missing = {}
  if not signal then
    return missing, pending, occupied
  end

  for _, key in ipairs(decode(signal)) do
    key = key == "sc" and pickSuperconductor(pending) or key
    wanted[key] = FLUIDS[key].amount
    local need = wanted[key] - (inserted[key] or 0) - (pending[key] or 0)
    if need > 0 then
      missing[#missing + 1] = { key = key, amount = need }
    end
  end

  if unknown then
    failure = unknown .. " was inserted"
  end
  for key, amount in pairs(inserted) do
    if amount > (wanted[key] or 0) then
      failure = string.format("%s L %s inserted, %s requested", tui.fmt(amount),
        FLUIDS[key].label, tui.fmt(wanted[key] or 0))
    end
  end
  for key in pairs(pending) do
    if not wanted[key] and not failure then
      failure = FLUIDS[key].label .. " left in the hatch, not requested"
    end
  end
  return missing, pending, occupied
end

local function complete()
  for key, amount in pairs(wanted) do
    if inserted[key] ~= amount then
      return false
    end
  end
  return true
end

local function step(cycle)
  if cycle.new then
    tui.clearAlert("failed")
    tui.clearAlert("short")
    tui.clearAlert("foreign")
  end
  if cycle.new or computer.uptime() - stockTime > cfg.STOCK_INTERVAL then
    scanSources()
  end
  local missing, pending, occupied = observe(cycle)
  if cycle.new then
    tui.log("cycle started, signal %s", tostring(signalText))
  end
  if not signal then
    verdict = "NO SIGNAL"
    tui.alert("sensor", "cannot read the control signal, run `degasser info`")
    return nil
  end
  tui.clearAlert("sensor")
  if failure then
    verdict = "FAILED"
    tui.alert("failed", "%s: this cycle is lost", failure)
    return nil
  elseif complete() then
    verdict = "OK"
    return nil
  elseif #missing == 0 then
    verdict = "DRAINING"
    return nil
  elseif cycle.remaining < cfg.TIME_MARGIN then
    verdict = "TOO LATE"
    return nil
  end
  verdict = "DOSING"
  return function() dose(missing, pending, occupied) end
end

--------------------------------------------------------------- display ----

local function rows()
  local names = {}
  for _, key in ipairs(ORDER) do
    if wanted[key] then
      names[#names + 1] = FLUIDS[key].label
    end
  end
  local request = not signal and "-" or #names > 0 and table.concat(names, " + ") or "nothing"
  local color = (verdict == "OK" and tui.GREEN)
    or ((verdict == "FAILED" or verdict == "NO SIGNAL") and tui.RED) or tui.YELLOW
  local list = {
    { string.format("Signal %s: %s", signal and string.format("%04d", tonumber(signalText)) or "-", request) },
    { string.format("State  %s   output x%s", verdict, multiplier and string.format("%.2f", multiplier) or "?"), color },
    { string.format(" %s %9s %9s %9s", tui.pad("Fluid", 14), "Stock", "Request", "Inserted"), tui.GREY },
  }
  for _, key in ipairs(ORDER) do
    local fluid, source = FLUIDS[key], sources[key]
    -- Superconductors: only the tiers in stock or requested.
    if source or wanted[key] or not fluid.superconductor then
      local stock = source and source.amount or 0
      local fg = tui.WHITE
      if stock < fluid.amount then
        fg = tui.RED
      elseif wanted[key] then
        fg = inserted[key] == wanted[key] and tui.GREEN or tui.YELLOW
      end
      list[#list + 1] = { string.format(" %s %9s %9s %9s", tui.pad(fluid.label, 14), tui.fmt(stock),
        wanted[key] and tui.fmt(wanted[key]) or "-", inserted[key] and tui.fmt(inserted[key]) or "-"), fg }
    end
  end
  return list
end

wl.run({
  title = "Residual Degasser",
  tier = 7,
  machine = "purificationunitdegasifier",
  machineAddress = cfg.MACHINE_ADDRESS,
  enableFrequency = cfg.ENABLE_FREQUENCY,
  redstoneAddress = cfg.REDSTONE_ADDRESS,
  poll = cfg.POLL_INTERVAL,
  setup = setup,
  step = step,
  rows = rows,
  describe = function()
    local list = {}
    for _, link in ipairs(links) do
      list[#list + 1] = "input hatch: " .. wl.place(link.t, link.hatch)
    end
    for _, key in ipairs(ORDER) do
      local source = sources[key]
      if source then
        list[#list + 1] = string.format("%s: %s, %s L", FLUIDS[key].label,
          wl.place(source.t, source.side), tui.fmt(source.amount))
      end
    end
    return list
  end,
  inspect = function(cycle)
    observe(cycle)
    local list = { "parsed signal: " .. tostring(signalText) }
    for key, amount in pairs(wanted) do
      list[#list + 1] = string.format("requested: %d L %s", amount, FLUIDS[key].label)
    end
    return list
  end,
}, ...)
