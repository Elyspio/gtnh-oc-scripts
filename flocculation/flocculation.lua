-- flocculation.lua
-- Feeds exactly INJECT_AMOUNT L of Polyaluminium Chloride into a Flocculation
-- Purification Unit (GT5U, water tier 3) per purification cycle.
--
-- Mechanics (MTEPurificationUnitFlocculation):
--   - every 20 ticks the unit drains all the PAC of its input hatch and sums
--     it over the recipe;
--   - each full 100 000 L adds 10% success (base chance 10%);
--   - any amount above a multiple of 100 000 L is penalised.
--
-- Loop: the controller sensors give the amount consumed this cycle, so each
-- pass adds one 100 000 L level until the target is reached. With a low
-- stock, only full levels are injected. Rebooting mid-cycle is safe.
--
-- Setup: transposer touching the PAC buffer tank and the front face of the
-- FPU input hatch; adapter touching the unit controller.
--
-- Usage: flocculation [headless | info]. Settings: flocculation.cfg.

local config = require("config")
local tui = require("tui")
local wl = require("waterline")

---------------------------------------------------------------- config ----

-- Defaults, overridden by flocculation.cfg (documented in flocculation.cfg.example).
local cfg = config.load("flocculation", {
  INJECT_AMOUNT = 900000,
  SOURCE_SIDE = config.optional(),
  HATCH_SIDE = config.optional(),
  TRANSPOSER_ADDRESS = config.optional(),
  MACHINE_ADDRESS = config.optional(),
  ENABLE_FREQUENCY = config.optional(),
  REDSTONE_ADDRESS = config.optional(),
  POLL_INTERVAL = 0.5,
  TIME_MARGIN = 5,
})

------------------------------------------------------------- constants ----

local LEVEL = 100000 -- L per +10 %
local isPac = wl.fluidContaining("polyaluminium")

----------------------------------------------------------------- state ----

local source, hatch
local consumed, pending = nil, 0

local function setup()
  source = wl.findSource(wl.transposers(cfg.TRANSPOSER_ADDRESS), "Polyaluminium Chloride", isPac, cfg.SOURCE_SIDE)
  hatch = cfg.HATCH_SIDE or wl.findHatch(source.t, "input", nil, { [source.side] = true }, "HATCH_SIDE")
  local capacity = 0
  for _, info in ipairs(wl.tanks(source.t, hatch) or {}) do
    capacity = math.max(capacity, info.capacity or 0)
  end
  if capacity < LEVEL then
    error(string.format("input hatch holds %d L, need %d L (use an EV+ hatch)", capacity, LEVEL), 0)
  end
end

-- Pending is read before the sensors: PAC drained in between is counted
-- twice (dose delayed by one pass), never missed (double dose).
local function observe(cycle)
  pending = wl.fluidAmount(source.t, hatch, isPac)
  consumed = wl.number(wl.find(cycle.sensors(),
    { "flocculation.consumed" }, { "consumed this cycle" }, { "consumed" }))
  wl.refreshSource(source)
end

local function step(cycle)
  observe(cycle)
  if not consumed then
    tui.alert("sensor", "cannot read the consumed amount, run `flocculation info`")
    return nil
  end
  tui.clearAlert("sensor")

  local total = consumed + pending
  local target = math.min(cfg.INJECT_AMOUNT, math.floor((total + source.amount) / LEVEL) * LEVEL)
  if total >= cfg.INJECT_AMOUNT or cycle.remaining < cfg.TIME_MARGIN then
    return nil
  end
  if target <= total then
    tui.alert("stock", "stock too low (%s L), %s / %s L injected", tui.fmt(source.amount),
      tui.fmt(total), tui.fmt(cfg.INJECT_AMOUNT))
    return nil
  end
  tui.clearAlert("stock")
  if pending > 0 then
    return nil -- the unit empties the hatch every second
  end

  return function()
    local amount = LEVEL - total % LEVEL
    local moved = wl.transferFluid(source, hatch, amount)
    if moved == 0 then
      tui.alert("blocked", "no PAC moved (hatch blocked, or not its front face?)")
    else
      tui.clearAlert("blocked")
      tui.log("+%s L PAC, %s / %s L", tui.fmt(moved), tui.fmt(total + moved), tui.fmt(cfg.INJECT_AMOUNT))
    end
  end
end

--------------------------------------------------------------- display ----

local function rows()
  local total = (consumed or 0) + pending
  return {
    { string.format("Injected  %s / %s L", tui.fmt(total), tui.fmt(cfg.INJECT_AMOUNT)),
      total >= cfg.INJECT_AMOUNT and tui.GREEN or tui.YELLOW },
    { string.format("Buffer    %s L", tui.fmt(source.amount)),
      source.amount < cfg.INJECT_AMOUNT and total < cfg.INJECT_AMOUNT and tui.RED or tui.WHITE },
  }
end

wl.run({
  title = "Flocculation",
  tier = 3,
  machine = "purificationunitflocculator",
  machineAddress = cfg.MACHINE_ADDRESS,
  enableFrequency = cfg.ENABLE_FREQUENCY,
  redstoneAddress = cfg.REDSTONE_ADDRESS,
  poll = cfg.POLL_INTERVAL,
  setup = setup,
  step = step,
  rows = rows,
  describe = function()
    return { string.format("PAC: %s, input hatch: %s", wl.place(source.t, source.side),
      wl.place(source.t, hatch)) }
  end,
  inspect = function(cycle)
    observe(cycle)
    return { "parsed consumed amount: " .. tostring(consumed) }
  end,
}, ...)
