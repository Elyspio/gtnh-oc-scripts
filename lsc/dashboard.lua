-- Bounded, in-memory LSC telemetry. Each range keeps about one bucket
-- per column of a tier 3 screen, independent of the polling interval.
local tui = require("tui")
local dashboard = {}
local cyan, violet, orange = 0x55DDFF, 0xCC99FF, 0xFFAA33
local ranges = {
  { label = "5m", seconds = 300, step = 2 },
  { label = "30m", seconds = 1800, step = 10 },
  { label = "1h", seconds = 3600, step = 20 },
  { label = "6h", seconds = 21600, step = 120 },
  { label = "24h", seconds = 86400, step = 480 },
}
local selected = 2
local observed, active = 0, 0
local lastTime, lastOutput, switched
local drain, nextSensor = nil, 0

function dashboard.nextRange()
  selected = selected % #ranges + 1
end

-- GregTech returns either translation keys with arguments or formatted text.
local function readDrain(lsc)
  local loss, load
  for _, line in ipairs(lsc.getSensorInformation()) do
    local text = line:gsub("§.", ""):lower()
    local number = text:match("%d[%d,%. ]*")
    local value = number and tonumber((number:gsub("%D", "")))
    if text:find("passive_loss", 1, true) or text:find("passive loss", 1, true) then
      loss = value
    elseif text:find("avg_eu_out.sec", 1, true)
      or (text:find("avg eu out", 1, true) and text:find("second", 1, true)) then
      load = value
    end
  end
  if loss and load then
    return (loss + load) * 20
  end
end

function dashboard.gap()
  lastTime, drain, nextSensor = nil, nil, 0
end

function dashboard.record(now, stored, delta, output, lsc)
  if lastTime then
    local elapsed = now - lastTime
    observed = observed + elapsed
    if lastOutput then
      active = active + elapsed
    end
  end
  if not lastTime or output ~= lastOutput then
    switched = now
  end
  lastTime, lastOutput = now, output

  for _, range in ipairs(ranges) do
    local stamp = math.floor(now / range.step)
    local index = stamp % 182 + 1
    local bucket = range[index]
    if not bucket or bucket.stamp ~= stamp then
      bucket = { stamp = stamp, total = 0, count = 0 }
      range[index] = bucket
    end
    bucket.charge = stored
    if delta then
      bucket.total = bucket.total + delta / 100
      bucket.count = bucket.count + 1
    end
  end

  -- Sensor data is optional and must never block the charging decision.
  if now >= nextSensor and lsc.getSensorInformation then
    nextSensor = now + 5
    local ok, value = pcall(readDrain, lsc)
    if not ok and tui.interrupted(value) then
      error(value, 0)
    end
    drain = ok and value or nil
  end
end

local function duration(seconds)
  if not seconds or seconds < 0 then return "--" end
  if seconds >= 86400 then return string.format("%.1fd", seconds / 86400) end
  return string.format("%02dh%02dm", math.floor(seconds / 3600), math.floor(seconds / 60) % 60)
end

function dashboard.status(stored, delta, low, high, paused)
  local rate = delta and delta / 5
  local load = drain
  if not load and rate and rate < 0 and not lastOutput and lastTime - switched >= 5 then
    load = -rate
  end
  local reserve = duration(load and load > 0 and stored / load)
  local eta
  if not paused and rate and lastTime - switched >= 5 then
    if lastOutput and rate > 0 then
      eta = (high - stored) / rate
    elseif not lastOutput and rate < 0 then
      eta = (low - stored) / rate
    end
  end
  local duty = observed > 0 and string.format("%.1f%%", active / observed * 100) or "--"
  return "Reserve " .. reserve .. (not drain and load and " net" or ""),
    (lastOutput and "OFF in " or "ON in ") .. duration(eta), "Duty " .. duty
end

-- Merge adjacent buckets on narrower screens. Gaps remain blank.
local function columns(range, width)
  local data = {}
  local stamp = math.floor(lastTime / range.step)
  for age = math.ceil(range.seconds / range.step), 0, -1 do
    local bucket = range[(stamp - age) % 182 + 1]
    if bucket and bucket.stamp == stamp - age then
      -- Anchor columns to fixed time slots. Poll jitter must not move two
      -- adjacent buckets into the same column and leave a hole beside it.
      local x = width - math.floor(age * range.step * width / range.seconds)
      if x > 0 then
        local col = data[x] or { total = 0, count = 0 }
        col.charge = bucket.charge
        col.total = col.total + bucket.total
        col.count = col.count + bucket.count
        data[x] = col
      end
    end
  end
  return data
end

local function axis(label)
  return string.format("%10s |", label)
end

local function energy(data, width, top, rows, low, high, eu)
  local floor, ceiling = low, high
  for _, col in pairs(data) do
    floor = math.min(floor, col.charge)
    ceiling = math.max(ceiling, col.charge)
  end
  local function level(n)
    return (n - floor) / (ceiling - floor) * (rows - 1)
  end
  local on, off = math.floor(level(low) + 0.5), math.floor(level(high) + 0.5)
  for _, col in pairs(data) do
    col.level = level(col.charge)
    col.row = math.floor(col.level + 0.5)
  end
  for y = rows - 1, 0, -1 do
    local label, color, empty = "", cyan, " "
    if y == off then
      label, color, empty = eu(high), tui.GREEN, "-"
    elseif y == on then
      label, color, empty = eu(low), orange, "-"
    elseif y == rows - 1 then
      label = eu(ceiling)
    elseif y == 0 then
      label = eu(floor)
    elseif y == math.floor(rows / 2) then
      label = eu(floor + y / (rows - 1) * (ceiling - floor))
    end
    local line = { axis(label) }
    for x = 1, width do
      local col = data[x]
      local point = col and col.row
      local prev = data[x - 1]
      local before = prev and prev.row
      if point == y then
        line[x + 1] = col.level > y and "▀" or "▄"
      elseif point and before and (before - y) * (point - y) < 0 then
        line[x + 1] = "│"
      else
        line[x + 1] = empty
      end
    end
    tui.line(top + rows - 1 - y, table.concat(line), color)
  end
end

local blocks = { "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" }

local function power(data, width, top, half, eu)
  local peak = 0
  for _, col in pairs(data) do
    if col.count > 0 then
      col.rate = col.total / col.count
      peak = math.max(peak, math.abs(col.rate))
    end
  end
  tui.line(top + half, axis("0") .. string.rep("-", width), tui.GREY)
  for side = -1, 1, 2 do
    for y = 1, half do
      local label = ""
      if y == half and peak > 0 then
        label = (side > 0 and "+" or "-") .. eu(peak)
      end
      local line = { axis(label) }
      for x = 1, width do
        local rate = data[x] and data[x].rate
        local block = " "
        if rate and rate * side > 0 then
          local amount = math.abs(rate) / peak * half - (y - 1)
          if amount > 0 then
            if side > 0 then
              block = blocks[math.ceil(math.min(1, amount) * 8)]
            else
              block = amount <= 0.5 and "▀" or "█"
            end
          end
        end
        line[x + 1] = block
      end
      tui.line(top + half - side * y, table.concat(line), side > 0 and tui.GREEN or tui.RED)
    end
  end
end

function dashboard.draw(w, h, low, high, eu)
  local range = ranges[selected]
  local width = w - 12
  local data = columns(range, width)
  local rows = math.floor((h - 13) * 0.5)
  local half = math.floor((h - 13) * 0.2)
  tui.line(8, " ENERGY HISTORY   EU   /   last " .. range.label, cyan)
  energy(data, width, 9, rows, low, high, eu)
  local top = 9 + rows
  tui.line(top, " POWER DELTA   EU/t   /   last " .. range.label, cyan)
  power(data, width, top + 1, half, eu)
  local bottom = top + 2 * half + 2
  tui.line(bottom, string.rep(" ", 12) .. "-" .. range.label ..
    string.rep(" ", width - #range.label - 4) .. "now", tui.GREY)
  tui.line(bottom + 1, " EVENTS", cyan)
  tui.drawLog(bottom + 2, h - 1)
end

dashboard.violet = violet
dashboard.cyan = cyan
dashboard.orange = orange
return dashboard
