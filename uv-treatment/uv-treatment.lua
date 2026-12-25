-- uv-treatment.lua
-- Swaps the lenses of a High Energy Laser Purification Unit (GT5U, water
-- tier 6).
--
-- Mechanics (MTEPurificationUnitUVTreatment):
--   - the unit requests 9 lenses in a fixed order, starting with Orundum;
--   - each requested lens found in the housing adds 10% success, then must
--     stay there 3.75 to 15 s, until the next one is requested;
--   - no lens or another lens in the housing during that time fails the recipe;
--   - after the 9th lens (90%), it must stay until the end of the recipe.
--
-- Loop: the controller sensors name the lens the housing must hold at any
-- time (the current one while it counts down, the next one once it must be
-- swapped). So: whenever the housing holds something else, swap. The Lens
-- Indicator Hatch signal is not needed.
--
-- Setup: transposer touching the FRONT face of the Lens Housing and an
-- inventory holding the 9 lenses; adapter touching the unit controller.
--
-- Usage: uv-treatment [headless | info]. Settings: uv-treatment.cfg.

local config = require("config")
local tui = require("tui")
local wl = require("waterline")

---------------------------------------------------------------- config ----

-- Defaults, overridden by uv-treatment.cfg (documented in uv-treatment.cfg.example).
local cfg = config.load("uv-treatment", {
  TRANSPOSER_ADDRESS = config.optional(),
  MACHINE_ADDRESS = config.optional(),
  HOUSING_SIDE = config.optional(),
  SOURCE_SIDE = config.optional(),
  ENABLE_FREQUENCY = config.optional(),
  REDSTONE_ADDRESS = config.optional(),
  POLL_INTERVAL = 0.25,
})

-- Request order, for the display and the missing lens check only: the lens
-- moved is always the one named by the controller.
local LENSES = {
  { "Orundum" }, { "Amber" }, { "Aer", "Air", "Infused Air" }, { "Emerald" },
  { "Mana Diamond" }, { "Blue Topaz" }, { "Amethyst" }, { "Fluor-Buergerite" },
  { "Dilithium" },
}

----------------------------------------------------------------- state ----

local t, housing, source
local slots = {}      -- lens label -> source slot
local stock = {}      -- normalized lens label -> count in the source
local requested, inserted, swaps, failed

local function isLens(label)
  return wl.normalize(label):find("lens$") ~= nil
end

local function countLens(label, delta)
  if label then
    local key = wl.normalize(label)
    stock[key] = (stock[key] or 0) + delta
  end
end

local function scanSource()
  slots, stock = {}, {}
  for _, stack in ipairs(wl.stacks(t, source)) do
    if isLens(stack.label) then
      slots[stack.label] = slots[stack.label] or stack.slot
      countLens(stack.label, stack.size)
    end
  end
end

local function readHousing()
  local stack = t.getStackInSlot(housing, 1)
  if stack and (stack.size or 0) > 0 then
    return stack.label
  end
  return nil
end

local function lensCount(lens)
  for _, name in ipairs(lens) do
    local key = wl.normalize(name .. " lens")
    local count = (stock[key] or 0) + (inserted and wl.normalize(inserted) == key and 1 or 0)
    if count > 0 then
      return count
    end
  end
  return 0
end

local function checkLenses()
  local missing = {}
  for _, lens in ipairs(LENSES) do
    if lensCount(lens) == 0 then
      missing[#missing + 1] = lens[1]
    end
  end
  if #missing > 0 then
    tui.alert("missing", "lenses not found: %s", table.concat(missing, ", "))
  else
    tui.clearAlert("missing")
  end
end

local function setup()
  local candidates = {}
  for _, transposer in ipairs(wl.transposers(cfg.TRANSPOSER_ADDRESS)) do
    for side = 0, 5 do
      if side == cfg.HOUSING_SIDE
        or cfg.HOUSING_SIDE == nil and side ~= cfg.SOURCE_SIDE and wl.inventorySize(transposer, side) == 1 then
        candidates[#candidates + 1] = { transposer, side }
      end
    end
  end
  if #candidates ~= 1 then
    error(string.format("%d candidates for the Lens Housing, set TRANSPOSER_ADDRESS and HOUSING_SIDE",
      #candidates), 0)
  end
  t, housing = candidates[1][1], candidates[1][2]

  source = cfg.SOURCE_SIDE
  if not source then
    local best = 0
    for side = 0, 5 do
      if side ~= housing then
        local count = 0
        for _, stack in ipairs(wl.stacks(t, side)) do
          count = count + (isLens(stack.label) and 1 or 0)
        end
        if count > best then
          best, source = count, side
        end
      end
    end
  end
  if not source then
    error("no lens found on any transposer side, fill the source or set SOURCE_SIDE", 0)
  end
  inserted = readHousing()
  scanSource()
  checkLenses()
end

------------------------------------------------------------------ swap ----

local function findLens(label)
  local slot = slots[label]
  if slot then
    local stack = t.getStackInSlot(source, slot)
    if stack and stack.label == label then
      return slot
    end
  end
  scanSource()
  return slots[label]
end

-- Only called while the unit waits for `requested`: the housing may be empty
-- or hold anything without failing the recipe.
local function swap()
  local slot = findLens(requested)
  if not slot then
    tui.alert("lens", "%s requested but not in the source", requested)
    return
  end
  if inserted then
    if (t.transferItem(housing, source, 64, 1) or 0) == 0 then
      tui.alert("housing", "cannot take %s out (source full, or not the front face)", inserted)
      return
    end
  end
  if (t.transferItem(source, housing, 1, slot) or 0) == 0 then
    inserted = readHousing()
    tui.alert("housing", "cannot insert %s (not the front face?)", requested)
    return
  end
  tui.clearAlert("lens")
  tui.clearAlert("housing")
  tui.log("%s -> %s", inserted or "empty", requested)
  countLens(requested, -1)
  countLens(inserted, 1)
  inserted = requested
end

local function observe(cycle)
  local lines = cycle.sensors()
  requested = wl.text(wl.find(lines, { "lens_requested" }, { "lens requested" }))
  swaps = wl.number(wl.find(lines, { "lens_swaps" }, { "lens swaps" }))
  failed = wl.find(lines, { "removed_too_early" }, { "too early" }) ~= nil
  inserted = readHousing()
end

local function step(cycle)
  observe(cycle)
  if cycle.new then
    scanSource()
    checkLenses()
  end
  if not requested then
    -- The unit forgets its lens cycle when the server restarts mid-recipe.
    tui.alert("sensor", "the controller requests no lens, waiting for the next cycle")
    return nil
  end
  tui.clearAlert("sensor")
  if failed then
    tui.alert("failed", "a lens was removed too early, this cycle is lost")
    return nil
  end
  tui.clearAlert("failed")
  if inserted ~= requested then
    return swap
  end
  return nil
end

--------------------------------------------------------------- display ----

local function rows()
  local list = { { string.format(" #  %s %5s  State", tui.pad("Lens", 18), "Stock"), tui.GREY } }
  local current
  for i, lens in ipairs(LENSES) do
    for _, name in ipairs(lens) do
      if requested and wl.normalize(requested) == wl.normalize(name .. " lens") then
        current = i
      end
    end
  end
  for i, lens in ipairs(LENSES) do
    local count = lensCount(lens)
    local state, color = "", tui.WHITE
    if count == 0 then
      state, color = "MISSING", tui.RED
    elseif current and i < current then
      state, color = "done", tui.GREY
    elseif i == current then
      if failed then
        state, color = "FAILED", tui.RED
      elseif inserted == requested then
        state, color = "IN", tui.GREEN
      else
        state, color = "REQUESTED", tui.YELLOW
      end
    end
    list[#list + 1] = { string.format(" %d  %s %5d  %s", i, tui.pad(lens[1], 18), count, state), color }
  end
  return list
end

wl.run({
  title = "Laser Purification",
  tier = 6,
  machine = "purificationunituvtreatment",
  machineAddress = cfg.MACHINE_ADDRESS,
  enableFrequency = cfg.ENABLE_FREQUENCY,
  redstoneAddress = cfg.REDSTONE_ADDRESS,
  poll = cfg.POLL_INTERVAL,
  setup = setup,
  step = step,
  rows = rows,
  describe = function()
    return { string.format("lenses: %s, housing: %s", wl.place(t, source), wl.place(t, housing)) }
  end,
  inspect = function(cycle)
    observe(cycle)
    return { string.format("requested: %s, housing: %s, swaps: %s, failed: %s",
      tostring(requested), tostring(inserted), tostring(swaps), tostring(failed)) }
  end,
}, ...)
