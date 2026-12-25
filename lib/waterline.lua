-- waterline.lua
-- Water purification library, shared by flocculation, ph-neutralizer,
-- plasma-heater, uv-treatment and degasser: component and side detection, GT
-- sensor parsing, fluid transfers, and wl.run(script), which follows the
-- purification cycle and shows it (see tui.lua for the screen itself).
--
-- A script is a table:
--   title, tier           shown in the header
--   machine               part of the controller's meta name
--   machineAddress        optional gt_machine address override
--   enableFrequency       optional wireless frequency gating the controller
--   redstoneAddress       optional redstone card address override
--   poll                  seconds between two steps
--   setup(machine)        detects components; an error() is shown and retried
--   describe()            optional, detected setup as a list of lines
--   step(cycle)           called on every poll while a recipe runs; only
--                         observes, and returns the action to do (a function)
--                         or nil. Actions are skipped while paused.
--   rows()                status lines for the TUI: { { text, color }, ... }
--   inspect(cycle)        optional, extra lines for the info mode
--
-- cycle: { progress, max, remaining (s), new, fromStart, success, sensors() }

local component = require("component")
local computer = require("computer")
local sides = require("sides")
local tui = require("tui")

local wl = {}

local SETUP_RETRY = 10   -- seconds between two detection attempts
local HISTORY_SIZE = 20  -- cycles used for the average success
local STALE = {}         -- error value: the sensors belong to the next cycle

------------------------------------------------------------------ text ----

-- Lowercase letters and digits only, to compare names and labels.
function wl.normalize(s)
  return (string.lower(tostring(s or "")):gsub("[^%w]", ""))
end

------------------------------------------------------------ components ----

function wl.proxy(address)
  local full, reason = component.get(address)
  if not full then
    error(string.format("component %s: %s", address, tostring(reason)), 0)
  end
  return component.proxy(full)
end

-- All transposers, or only those of `addresses` (one address or a list).
function wl.transposers(addresses)
  local list = {}
  if type(addresses) == "string" then
    addresses = { addresses }
  end
  if addresses then
    for _, address in ipairs(addresses) do
      list[#list + 1] = wl.proxy(address)
    end
  else
    for address in component.list("transposer", true) do
      list[#list + 1] = component.proxy(address)
    end
  end
  if #list == 0 then
    error("no transposer component connected", 0)
  end
  return list
end

function wl.place(t, side)
  return string.format("%s (%s)", sides[side], t.address:sub(1, 8))
end

-- Hatches are gt_machine components too, so the controller is picked by meta
-- name; a single gt_machine is accepted whatever its name.
local function findMachine(address, metaName)
  if address then
    return wl.proxy(address)
  end
  local all, matches, names = {}, {}, {}
  for addr in component.list("gt_machine", true) do
    local p = component.proxy(addr)
    local ok, name = pcall(p.getName)
    name = string.lower(tostring(ok and name or "?"))
    all[#all + 1] = p
    names[#names + 1] = name
    if name:find(metaName, 1, true) then
      matches[#matches + 1] = p
    end
  end
  if #matches == 1 then
    return matches[1]
  elseif #matches == 0 and #all == 1 then
    return all[1]
  elseif #all == 0 then
    error("no gt_machine component (adapter touching the controller)", 0)
  end
  error(string.format("%d controllers match '%s', set MACHINE_ADDRESS. Found: %s",
    #matches, metaName, table.concat(names, ", ")), 0)
end

---------------------------------------------------------------- fluids ----

-- Matcher on the exact normalized fluid name or label.
function wl.fluidNamed(...)
  local accepted = {}
  for _, name in ipairs({ ... }) do
    accepted[wl.normalize(name)] = true
  end
  return function(fluid)
    return accepted[wl.normalize(fluid.name)] or accepted[wl.normalize(fluid.label)] or false
  end
end

-- Matcher on parts of the normalized fluid name or label (all must match).
function wl.fluidContaining(...)
  local parts = { ... }
  local function contains(s)
    s = wl.normalize(s)
    for _, part in ipairs(parts) do
      if not s:find(part, 1, true) then
        return false
      end
    end
    return true
  end
  return function(fluid)
    return contains(fluid.name) or contains(fluid.label)
  end
end

-- Tanks on a side: { { name, label, amount, capacity }, ... }, index = tank.
-- nil when there is no tank.
function wl.tanks(t, side)
  local infos = t.getFluidInTank(side)
  if type(infos) ~= "table" then
    return nil
  end
  if infos.capacity then
    infos = { infos }
  end
  if infos[1] == nil then
    return nil
  end
  return infos
end

function wl.fluidAmount(t, side, match)
  local total = 0
  for _, info in ipairs(wl.tanks(t, side) or {}) do
    if (info.amount or 0) > 0 and match(info) then
      total = total + info.amount
    end
  end
  return total
end

-- Reads a source { t, side, match }: sets amount, tank and multi.
function wl.refreshSource(source)
  source.amount, source.tank, source.multi = 0, nil, false
  local infos = wl.tanks(source.t, source.side) or {}
  source.multi = #infos > 1
  for tank, info in ipairs(infos) do
    if (info.amount or 0) > source.amount and source.match(info) then
      source.amount, source.tank = info.amount, tank
    end
  end
  return source.amount
end

-- Side holding the most of a fluid. `side` restricts the search.
function wl.findSource(transposers, what, match, side)
  local best
  for _, t in ipairs(transposers) do
    for s = 0, 5 do
      if side == nil or s == side then
        local source = { t = t, side = s, match = match }
        if wl.refreshSource(source) > 0 and (not best or source.amount > best.amount) then
          best = source
        end
      end
    end
  end
  if not best then
    error(string.format("no %s found on any transposer side, fill the source", what), 0)
  end
  return best
end

-- The single tank side of `t` not in `exclude`; a side already holding the
-- fluid wins. `setting` names the config entry to set when ambiguous.
function wl.findHatch(t, what, match, exclude, setting)
  local candidates, holding = {}, {}
  for s = 0, 5 do
    if not exclude[s] and wl.tanks(t, s) then
      candidates[#candidates + 1] = s
      if match and wl.fluidAmount(t, s, match) > 0 then
        holding[#holding + 1] = s
      end
    end
  end
  if #holding == 1 then
    return holding[1]
  elseif #candidates == 1 then
    return candidates[1]
  end
  local names = {}
  for i, s in ipairs(candidates) do
    names[i] = sides[s]
  end
  error(string.format("cannot tell the %s hatch side of transposer %s (candidates: %s), set %s",
    what, t.address:sub(1, 8), #names > 0 and table.concat(names, ", ") or "none", setting), 0)
end

-- Moves up to `amount` L from a refreshed source. Returns the moved amount.
-- The call blocks about amount / 16000 s (OC rate limit).
function wl.transferFluid(source, hatchSide, amount)
  if amount <= 0 or not source.tank then
    return 0
  end
  local ok, moved
  if source.multi then
    -- The OC source tank argument is 0-based, unlike getFluidInTank.
    ok, moved = source.t.transferFluid(source.side, hatchSide, amount, source.tank - 1)
  else
    ok, moved = source.t.transferFluid(source.side, hatchSide, amount)
  end
  moved = ok and moved or 0
  source.amount = source.amount - moved
  return moved
end

----------------------------------------------------------------- items ----

function wl.inventorySize(t, side)
  local size = t.getInventorySize(side)
  return type(size) == "number" and size or 0
end

-- { { slot, size, label }, ... } of the non-empty slots of a side.
function wl.stacks(t, side)
  local list = {}
  local size = wl.inventorySize(t, side)
  if size == 0 then
    return list
  end
  local function add(slot, stack)
    if type(stack) == "table" and (stack.size or 0) > 0 then
      list[#list + 1] = { slot = slot, size = stack.size, label = tostring(stack.label or "") }
    end
  end
  local all = t.getAllStacks and t.getAllStacks(side)
  if all then
    for index, stack in pairs(all.getAll()) do
      if type(index) == "number" then
        add(index + 1, stack) -- getAll is 0-based
      end
    end
    table.sort(list, function(a, b) return a.slot < b.slot end)
  else
    for slot = 1, size do
      add(slot, t.getStackInSlot(side, slot))
    end
  end
  return list
end

-- What each transposer touches, to help when the detection fails.
local function describeTransposers()
  local lines = {}
  for address in component.list("transposer", true) do
    local t = component.proxy(address)
    lines[#lines + 1] = "transposer " .. address:sub(1, 8)
    for side = 0, 5 do
      local found = {}
      for _, info in ipairs(wl.tanks(t, side) or {}) do
        found[#found + 1] = (info.amount or 0) > 0
          and string.format("%s %s L", info.label or info.name, tui.fmt(info.amount)) or "empty tank"
      end
      local size = wl.inventorySize(t, side)
      if size > 0 then
        local stacks = wl.stacks(t, side)
        for i = 1, math.min(3, #stacks) do
          found[#found + 1] = string.format("%s x%d", stacks[i].label, stacks[i].size)
        end
        found[#found + 1] = string.format("%d/%d slots used", #stacks, size)
      end
      if #found > 0 then
        lines[#lines + 1] = string.format("  %s: %s", sides[side], table.concat(found, ", "))
      end
    end
  end
  return lines
end

--------------------------------------------------------------- sensors ----

-- Sensor lines come either translated ("Current temperature: <sec>e500K") or
-- encoded ("GT5U.infodata...temperature\\<sec>e500"), depending on the GT
-- version, so lines are searched by parts of the key or of the English text.
local SECTION = "\194\167" -- the Minecraft formatting char, UTF-8 encoded

function wl.strip(s)
  return (tostring(s):gsub(SECTION .. ".", ""))
end

-- Last line containing all parts of the first matching alternative:
-- wl.find(lines, { "heating", "cycle" }, { "other spelling" }).
function wl.find(lines, ...)
  for _, parts in ipairs({ ... }) do
    local found
    for _, line in ipairs(lines) do
      line = tostring(line)
      local plain = string.lower(wl.strip(line))
      local ok = true
      for _, part in ipairs(parts) do
        ok = ok and plain:find(part, 1, true) ~= nil
      end
      if ok then
        found = line
      end
    end
    if found then
      return found
    end
  end
  return nil
end

-- The colored number of a line, else its last number.
function wl.number(line)
  if not line then
    return nil
  end
  local value = line:match(SECTION .. "%x%s*(%d[%d%.,]*)")
  if not value then
    for n in wl.strip(line):gmatch("%d[%d%.,]*") do
      value = n
    end
  end
  return value and tonumber((value:gsub(",", ""):gsub("%.$", "")))
end

-- The colored text at the end of a line.
function wl.text(line)
  local value = line and line:match(".*" .. SECTION .. "%x(.-)%s*$")
  return value ~= "" and value or nil
end

------------------------------------------------------------------ main ----

function wl.run(script, ...)
  local mode = ...
  local machine, redstone
  local ready, nextSetup, problem = false, 0, nil
  local paused, enabled = false, nil
  local cycle = nil                -- running cycle, nil when idle
  local polled = false             -- a poll already happened
  local history, cycles = {}, 0

  -- Aborts the step when the recipe ended since the start of the poll: the
  -- sensors would already describe the next one.
  local function readSensors(c)
    local lines = machine.getSensorInformation() or {}
    if (machine.getWorkMaxProgress() or 0) == 0 or machine.getWorkProgress() < c.progress then
      error(STALE, 0)
    end
    local success = wl.number(wl.find(lines, { "success_chance" }, { "success chance" }))
    c.success = success or c.success
    return lines
  end

  local function setup()
    machine = findMachine(script.machineAddress, script.machine)
    if script.enableFrequency then
      if script.redstoneAddress then
        redstone = wl.proxy(script.redstoneAddress)
      elseif component.isAvailable("redstone") then
        redstone = component.getPrimary("redstone")
      end
      if not redstone or not redstone.setWirelessFrequency then
        error("ENABLE_FREQUENCY needs a tier 2 redstone card (wireless, WR-CBE)", 0)
      end
      redstone.setWirelessFrequency(script.enableFrequency)
    end
    script.setup(machine)
  end

  -- Retried, so that the script survives a boot before the sources are
  -- filled or the components attached.
  local function trySetup()
    local ok, err = pcall(setup)
    ready = ok
    if ok then
      problem = nil
      tui.log("ready: %s", tostring(machine.getName()))
      for _, text in ipairs(script.describe and script.describe() or {}) do
        tui.log("%s", text)
      end
      return
    end
    nextSetup = computer.uptime() + SETUP_RETRY
    if problem ~= tostring(err) then
      problem = tostring(err)
      tui.error("setup: %s", problem)
    end
  end

  -- A running recipe still finishes, and keeps being served, after the
  -- signal turns OFF.
  local function gate()
    if not redstone then
      return
    end
    local input = redstone.getWirelessInput()
    local on = input == true or (type(input) == "number" and input > 0)
    if on ~= enabled then
      machine.setWorkAllowed(on)
      enabled = on
      tui.log("frequency %d %s: controller %s", script.enableFrequency,
        on and "ON" or "OFF", on and "enabled" or "disabled")
    end
  end

  local function endCycle()
    cycles = cycles + 1
    if cycle.success then
      history[#history + 1] = cycle.success
      if #history > HISTORY_SIZE then
        table.remove(history, 1)
      end
    end
    tui.log("cycle ended, success %s", cycle.success and string.format("%.0f%%", cycle.success) or "unknown")
    cycle = nil
  end

  local function readCycle()
    local max = machine.getWorkMaxProgress() or 0
    local progress = machine.getWorkProgress() or 0
    -- Cycles chain without an idle tick: a new one shows as a progress drop.
    if cycle and (max == 0 or progress < cycle.progress) then
      endCycle()
    end
    if max > 0 then
      if cycle then
        cycle.new = false
      else
        cycle = { new = true, fromStart = polled or progress < 40 }
        cycle.sensors = function() return readSensors(cycle) end
      end
      cycle.progress, cycle.max = progress, max
      cycle.remaining = (max - progress) / 20
    end
    polled = true
  end

  local function poll()
    gate()
    readCycle()
    if cycle then
      local ok, action = pcall(script.step, cycle)
      if not ok and action ~= STALE then
        error(action, 0)
      end
      if ok and action and not paused then
        action()
      end
    end
  end

  local function tick()
    if not ready then
      if computer.uptime() < nextSetup then
        return
      end
      trySetup()
      if not ready then
        return
      end
    end
    local ok, err = pcall(poll)
    if ok then
      problem = nil
    elseif tui.interrupted(err) then
      error(err, 0)
    elseif problem ~= tostring(err) then
      problem = tostring(err)
      tui.error("ERROR: %s", problem)
      computer.beep(400, 0.3)
    end
  end

  --------------------------------------------------------------- info ----

  if mode == "info" then
    local ok, reason = pcall(setup)
    if not ok then
      print("setup failed: " .. tostring(reason))
      for _, text in ipairs(describeTransposers()) do
        print(text)
      end
      return
    end
    print("machine: " .. tostring(machine.getName()))
    for _, text in ipairs(script.describe and script.describe() or {}) do
      print(text)
    end
    print("sensor information:")
    for i, line in ipairs(machine.getSensorInformation() or {}) do
      print(string.format("  %2d: %s", i, wl.strip(line)))
    end
    readCycle()
    print("recipe: " .. (cycle and string.format("%d / %d ticks", cycle.progress, cycle.max) or "idle"))
    if script.inspect then
      for _, text in ipairs(script.inspect(cycle or { sensors = function()
        return machine.getSensorInformation() or {}
      end, remaining = 0 })) do
        print(text)
      end
    end
    return
  end

  ---------------------------------------------------------------- TUI ----

  local function average()
    local sum = 0
    for _, success in ipairs(history) do
      sum = sum + math.min(100, success)
    end
    return #history > 0 and sum / #history or nil
  end

  local function drawHeader(w)
    local status, fg = "IDLE", tui.GREY
    if not ready then
      status, fg = "NOT READY", tui.RED
    elseif problem then
      status, fg = "ERROR", tui.RED
    elseif paused then
      status, fg = "PAUSED", tui.YELLOW
    elseif cycle then
      status, fg = "RUNNING", tui.GREEN
    end
    local header = string.format("T%d %s | %s", script.tier, script.title, status)
    if enabled ~= nil then
      header = header .. string.format(" | freq %d %s", script.enableFrequency, enabled and "ON" or "OFF")
    end
    tui.line(1, header, fg)

    if problem then
      tui.line(2, problem, tui.RED)
    elseif cycle then
      local barWidth = math.max(10, w - 34)
      local filled = math.floor(barWidth * cycle.progress / cycle.max)
      tui.line(2, string.format("[%s%s] %3d / %d s  success %s",
        string.rep("#", filled), string.rep(".", barWidth - filled),
        math.floor(cycle.progress / 20), math.floor(cycle.max / 20),
        cycle.success and string.format("%.0f%%", cycle.success) or "?"))
    else
      tui.line(2, "waiting for a cycle", tui.GREY)
    end
    tui.line(3, "")
  end

  local function draw(w, h)
    drawHeader(w)
    local y = 4
    for _, row in ipairs(ready and script.rows() or {}) do
      if y < h then
        tui.line(y, row[1], row[2])
        y = y + 1
      end
    end
    if y < h then
      tui.line(y, "")
      tui.drawLog(y + 1, h - 1)
    end
    local avg = average()
    tui.line(h, string.format("[p]ause [r]escan [q]uit   cycles %d%s", cycles,
      avg and string.format("  average %.0f%%", avg) or ""), tui.GREY)
  end

  local function key(k)
    if k == "p" then
      paused = not paused
      tui.log(paused and "paused: nothing is moved" or "resumed")
    elseif k == "r" then
      ready, nextSetup = false, 0
      tui.clearAlert()
    end
    return true
  end

  tui.run({ headless = mode == "headless", poll = script.poll, tick = tick, draw = draw, key = key })
end

return wl
