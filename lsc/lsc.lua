-- Lapotronic Super Capacitor: wireless charging request with hysteresis.
local component = require("component")
local config = require("config")
local tui = require("tui")

local cfg = config.load("lsc", {
  LSC_ADDRESS = "724054d6-1c7a-4e67-b5cd-437b6dc1d8a7",
  FREQUENCY = 1,
  MIN_PERCENT = 70,
  MAX_PERCENT = 80,
  USE_EU_LIMITS = true,
  MIN_EU = 19.025e12,
  MAX_EU = 38.05e12,
  POLL_INTERVAL = 1,
})

assert(0 <= cfg.MIN_PERCENT and cfg.MIN_PERCENT < cfg.MAX_PERCENT and cfg.MAX_PERCENT <= 100,
  "Expected 0 <= MIN_PERCENT < MAX_PERCENT <= 100")
assert(0 <= cfg.MIN_EU and cfg.MIN_EU < cfg.MAX_EU, "Expected 0 <= MIN_EU < MAX_EU")
assert(cfg.FREQUENCY > 0 and cfg.FREQUENCY % 1 == 0, "Expected a positive integer FREQUENCY")
assert(cfg.POLL_INTERVAL > 0, "Expected a positive POLL_INTERVAL")

local paused = false
local stored, capacity, output
local low, high
local problem

local function eu(value)
  if value >= 1e18 then
    return string.format("%.2fE", value / 1e18)
  elseif value >= 1e15 then
    return string.format("%.2fP", value / 1e15)
  elseif value >= 1e12 then
    return string.format("%.2fT", value / 1e12)
  end
  return tui.fmt(value)
end

local function signal(value)
  return value and "ON" or "OFF"
end

local function update()
  local lsc = assert(component.proxy(cfg.LSC_ADDRESS), "LSC unavailable")
  local getCapacity = lsc.getEUCapacity or lsc.getEUMaxStored
  assert(lsc.getEUStored and getCapacity, "Check LSC_ADDRESS")
  stored, capacity = lsc.getEUStored(), getCapacity()
  assert(type(capacity) == "number" and capacity > 0, "Invalid LSC capacity")
  assert(type(stored) == "number" and stored >= 0, "Invalid stored EU")
  -- Keep the targets reachable on smaller capacitors.
  low = capacity * (cfg.MIN_PERCENT / 100)
  high = capacity * (cfg.MAX_PERCENT / 100)
  if cfg.USE_EU_LIMITS then
    low = math.min(cfg.MIN_EU, low)
    high = math.min(cfg.MAX_EU, high)
  end

  local rs = component.redstone
  assert(rs.setWirelessFrequency, "Wireless redstone card required")
  if rs.getWirelessFrequency() ~= cfg.FREQUENCY then
    assert(not paused, "Wrong frequency while paused")
    rs.setWirelessFrequency(cfg.FREQUENCY)
    assert(rs.getWirelessFrequency() == cfg.FREQUENCY, "Cannot set wireless frequency")
  end
  local current = rs.getWirelessOutput()
  assert(type(current) == "boolean", "Cannot read wireless output")
  if not paused then
    local target = current
    if stored <= low then
      target = true
    elseif stored >= high then
      target = false
    end
    if target ~= current then
      rs.setWirelessOutput(target)
      current = rs.getWirelessOutput()
      assert(current == target, "Wireless output did not switch")
    end
  end
  if current ~= output then
    tui.log("Redstone %s at %s EU", signal(current), eu(stored))
  end
  output = current
end

local function tick()
  local ok, err = pcall(update)
  if not ok then
    if tui.interrupted(err) then
      error(err, 0)
    end
    problem = tostring(err):gsub("^.-:%d+: ", "")
    output = nil
    tui.alert("lsc", "%s", problem)
  elseif problem then
    problem = nil
    tui.clearAlert("lsc")
  end
end

local function draw(w, h)
  tui.line(1, "Lapotronic Super Capacitor | " .. (paused and "PAUSED" or "AUTO"),
    paused and tui.YELLOW or tui.WHITE)
  tui.line(2, low and string.format("ON <= %s  OFF >= %s EU", eu(low), eu(high)) or "", tui.GREY)
  if problem then
    tui.line(3, problem, tui.RED)
    tui.line(4, "Retrying...", tui.YELLOW)
    tui.line(5, "Redstone: ?")
  else
    local width = math.max(0, w - 17)
    local ratio = stored / high
    local filled = math.floor(width * math.min(ratio, 1))
    tui.line(3, string.format("Target [%s%s] %6.1f%%", string.rep("#", filled),
      string.rep(".", width - filled), ratio * 100))
    tui.line(4, "Stored: " .. eu(stored) .. " / " .. eu(capacity) .. " EU")
    tui.line(5, "Redstone: " .. signal(output) .. "   Freq " .. cfg.FREQUENCY,
      output and tui.GREEN or tui.GREY)
  end
  tui.drawLog(7, h - 1)
  tui.line(h, (paused and "[p] resume" or "[p] pause") .. "   [q] quit", tui.GREY)
end

local function key(k)
  if k == "p" then
    paused = not paused
    tui.log(paused and "Control paused" or "Control resumed")
    return true
  end
end

tui.run({
  headless = (...) == "headless",
  poll = cfg.POLL_INTERVAL,
  tick = tick,
  draw = draw,
  key = key,
})
