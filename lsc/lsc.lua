-- Lapotronic Super Capacitor: wireless charging request with hysteresis.
local component = require("component")
local computer = require("computer")
local config = require("config")
local tui = require("tui")
local headless = (...) == "headless"
local dashboard
if not headless and component.isAvailable("gpu") and component.gpu.getScreen() then
  dashboard = dofile("/home/lsc/dashboard.lua")
end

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
local startRequested = false
local startButton = "[S] Start now"
local stored, capacity, output
local low, high
local problem
local samples = {}
local delta

local function recordCharge(now)
  local cutoff = now - 5
  local last = samples[#samples]
  if last and last.time == now then
    last.charge = stored
  else
    samples[#samples + 1] = { time = now, charge = stored }
  end
  -- Keep the two readings bracketing the start of the rolling window.
  while samples[2] and samples[2].time <= cutoff do
    table.remove(samples, 1)
  end
  local a, b = samples[1], samples[2]
  if a.time <= cutoff and b then
    local fraction = (cutoff - a.time) / (b.time - a.time)
    delta = (stored - a.charge) - fraction * (b.charge - a.charge)
  end
end

local function eu(value)
  if value >= 1e18 then
    return string.format("%.2fE", value / 1e18)
  elseif value >= 1e15 then
    return string.format("%.2fP", value / 1e15)
  elseif value >= 1e12 then
    return string.format(value < 1e14 and "%.3fT" or "%.2fT", value / 1e12)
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
  local now = computer.uptime()
  recordCharge(now)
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
    if stored >= high then
      target = false
    elseif stored <= low or startRequested then
      target = true
    end
    if target ~= current then
      rs.setWirelessOutput(target)
      current = rs.getWirelessOutput()
      assert(current == target, "Wireless output did not switch")
    end
  end
  if current ~= output then
    local manual = startRequested and current and " (manual)" or ""
    tui.log("Redstone %s at %s EU%s", signal(current), eu(stored), manual)
  end
  output = current
  if dashboard then
    dashboard.record(now, stored, delta, output, lsc)
  end
end

local function tick()
  local ok, err = pcall(update)
  startRequested = false
  if not ok then
    if tui.interrupted(err) then
      error(err, 0)
    end
    problem = tostring(err):gsub("^.-:%d+: ", "")
    output = nil
    samples, delta = {}, nil
    if dashboard then dashboard.gap() end
    tui.alert("lsc", "%s", problem)
  elseif problem then
    problem = nil
    tui.clearAlert("lsc")
  end
end

local function startLabel()
  if problem then return "Unavailable" end
  if paused then return "Paused" end
  if output then return "Signal ON" end
  if stored >= high then return "Target met" end
  return startButton
end

local function requestStart()
  if startLabel() == startButton then
    startRequested = true
    return true
  end
end

local function draw(w, h)
  local charts = w >= 64 and h >= 24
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
    local color = stored < low / 2 and tui.RED or stored <= low and dashboard.orange
      or stored >= high and tui.GREEN or dashboard.cyan
    tui.line(3, string.format("Target [%s%s] %6.1f%%", string.rep("█", filled),
      string.rep("░", width - filled), ratio * 100), color)
    tui.line(4, "Stored: " .. eu(stored) .. " / " .. eu(capacity) .. " EU", dashboard.cyan)
    tui.line(5, "Redstone: " .. signal(output) .. "   Freq " .. cfg.FREQUENCY,
      output and tui.GREEN or tui.GREY)
  end
  if delta then
    local sign = delta > 0 and "+" or delta < 0 and "-" or ""
    local color = delta > 0 and tui.GREEN or delta < 0 and tui.RED or tui.GREY
    local amount = math.abs(delta)
    tui.line(6, string.format("Delta 5s: %s%s EU (%s%s EU/t)",
      sign, eu(amount), sign, eu(amount / 100)), color)
  else
    tui.line(6, "Delta 5s: --", tui.GREY)
  end
  if problem then
    tui.drawLog(7, h - 1)
  else
    local reserve, eta, duty = dashboard.status(stored, delta, low, high, paused)
    if charts then
      local col = math.floor(w / 3)
      tui.line(7, tui.pad(reserve, col) .. tui.pad(eta, col) .. duty, dashboard.violet)
      dashboard.draw(w, h, low, high, eu)
    else
      tui.line(7, reserve .. "   " .. eta, dashboard.violet)
      tui.line(8, duty, tui.GREY)
      tui.drawLog(9, h - 1)
    end
  end
  local label = startLabel()
  tui.line(h, tui.pad(label, #startButton) .. (paused and "  [p] resume" or "  [p] pause") ..
    (charts and "   [t] time range" or "") .. "   [q] quit", label == startButton and tui.GREEN or tui.GREY)
end

local function key(k)
  if k == "s" then
    return requestStart()
  elseif k == "p" then
    paused = not paused
    tui.log(paused and "Control paused" or "Control resumed")
    return true
  elseif k == "t" then
    dashboard.nextRange()
  end
end

local function touch(x, y)
  local _, height = tui.size()
  if y == height and x >= 1 and x <= #startButton then
    return requestStart()
  end
end

tui.run({
  headless = headless,
  background = 0x081525,
  poll = cfg.POLL_INTERVAL,
  tick = tick,
  draw = draw,
  key = key,
  touch = touch,
})
