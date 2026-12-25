-- elemental-duplicator.lua
-- Keeps several elements (items or fluids) stocked in AE2 with one GT++
-- Elemental Duplicator, with a small TUI to edit the targets.
--
-- Mechanics (MTEElementalDuplicator / MTEHatchElementalDataOrbHolder):
--   - the Data Orb Repository holds 16 Data Orbs (Elemental-Scan);
--   - the programmed circuit N in the repository selects the orb of slot N;
--     no circuit = no orb = the machine idles;
--   - the orb is only read when a recipe starts, so changing the circuit
--     never breaks the running batch.
--
-- Loop: every POLL_INTERVAL s, read the AE2 stock of each configured element.
-- Run the enabled element furthest below its min (relative deficit) until it
-- reaches its max, then pick the next one. Nothing below min: remove the
-- circuit. The circuit is a ghost one, set through Computronics
-- (gt_machine.setCircuitConfiguration, Computronics >= 1.9.13-GTNH).
--
-- Setup: adapter touching the Data Orb Repository; adapter touching an ME
-- controller or ME interface; UU-Matter kept in the input hatch; outputs
-- (bus + hatch, gases come out as fluids) into ME.
--
-- Usage:
--   elemental-duplicator           TUI: live status, add / edit / delete
--   elemental-duplicator headless  control loop only, logs to stdout
-- Targets are stored in CONFIG_FILE (edit them with the TUI).

local component = require("component")
local computer = require("computer")
local event = require("event")
local keyboard = require("keyboard")
local serialization = require("serialization")
local term = require("term")
local unicode = require("unicode")

---------------------------------------------------------------- config ----

-- Component addresses (full or abbreviated). nil = auto-detect.
local REPOSITORY_ADDRESS = nil -- gt_machine of the Data Orb Repository
local CONTROLLER_ADDRESS = nil -- gt_machine of the controller (status only)
local ME_ADDRESS = nil         -- me_controller or me_interface

local CONFIG_FILE = "/home/elemental-duplicator.cfg"

local POLL_INTERVAL = 5 -- seconds between stock reads

-- While an element runs and another one is below its min, switch after this
-- many seconds so one long refill cannot starve the others. 0 = never.
local MAX_RUN_SECONDS = 600

-- AE2 fluid name of UU-Matter, shown in the header only. nil = hide.
local UU_FLUID = "ic2uumatter"

-- Remove the circuit when the script stops (otherwise the last element keeps
-- running until UU-Matter runs out).
local CLEAR_ON_EXIT = true

--------------------------------------------------------------- helpers ----

local args = { ... }
local HEADLESS = args[1] == "headless"

local function log(fmt, ...)
  print(string.format("[%7.1f] " .. fmt, computer.uptime(), ...))
end

local function fmt(n)
  if n == nil then
    return "?"
  end
  local a = math.abs(n)
  if a >= 1e9 then
    return string.format("%.2fG", n / 1e9)
  elseif a >= 1e6 then
    return string.format("%.2fM", n / 1e6)
  elseif a >= 1e4 then
    return string.format("%.1fk", n / 1e3)
  end
  return tostring(math.floor(n))
end

-- "1500", "10k", "2.5M", "1G" -> integer, nil if invalid.
local function parseAmount(s)
  if s == nil then
    return nil
  end
  s = tostring(s):gsub("%s", ""):lower()
  local num, suffix = s:match("^([%d%.]+)([kmg]?)$")
  local value = tonumber(num or "")
  if not value then
    return nil
  end
  local mul = ({ [""] = 1, k = 1e3, m = 1e6, g = 1e9 })[suffix]
  return math.floor(value * mul + 0.5)
end

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function call(f, ...)
  local ok, a, b = pcall(f, ...)
  if ok then
    return a, b
  end
  return nil, a
end

------------------------------------------------------------ components ----

local function proxy(address)
  return component.proxy(component.get(address))
end

local function gtName(p)
  local name = call(function() return p.getName() end)
  return string.lower(tostring(name or ""))
end

local function findGt(address, accept, what)
  if address then
    return proxy(address)
  end
  local matches = {}
  for addr in component.list("gt_machine") do
    local p = component.proxy(addr)
    if accept(p, gtName(p)) then
      matches[#matches + 1] = p
    end
  end
  if #matches == 1 then
    return matches[1]
  end
  if what then
    error(string.format("%d %s found, set its address in the config", #matches, what), 0)
  end
  return nil
end

local repo = findGt(REPOSITORY_ADDRESS, function(p, name)
  return p.setCircuitConfiguration ~= nil and name:find("elementalorbholder", 1, true) ~= nil
end, nil) or findGt(nil, function(p)
  return p.setCircuitConfiguration ~= nil
end, "Data Orb Repository (gt_machine with setCircuitConfiguration)")

local controller = findGt(CONTROLLER_ADDRESS, function(_, name)
  return name:find("replicator", 1, true) ~= nil
end, nil)

-- Any component exposing the AE2 network API works (me_controller,
-- me_interface, a dual interface merged under another name, ...): detect it
-- by method, controllers first.
local me
if ME_ADDRESS then
  me = proxy(ME_ADDRESS)
else
  local seen, fallback = {}, nil
  for addr, kind in component.list() do
    seen[#seen + 1] = kind
    local p = component.proxy(addr)
    if p and p.getItemsInNetwork then
      if kind == "me_controller" then
        me = p
        break
      end
      fallback = fallback or p
    end
  end
  me = me or fallback
  if not me then
    table.sort(seen)
    error("no component with getItemsInNetwork (adapter touching an ME controller or ME interface). "
      .. "Connected: " .. table.concat(seen, ", "), 0)
  end
end

local gpu = component.isAvailable("gpu") and component.gpu or nil
if not HEADLESS and not gpu then
  error("no gpu / screen: run `elemental-duplicator headless`", 0)
end

----------------------------------------------------------------- stock ----

-- Fast path: getItemInNetwork({name, damage}), a single AE lookup. Older OC
-- builds only take getItemInNetwork(name, damage), which adds an empty NBT
-- tag and misses untagged items, so fall back to the getItemsInNetwork
-- filter (scans the whole network, slower but exact).
local tableLookupUnsupported = me.getItemInNetwork == nil

local function readItem(e)
  local filter = { name = e.name, damage = e.damage }
  if not tableLookupUnsupported then
    local ok, stack = pcall(me.getItemInNetwork, filter)
    if ok then
      return stack and stack.size or 0
    end
    if tostring(stack):find("string expected", 1, true) then
      tableLookupUnsupported = true
    end
  end
  local list = call(me.getItemsInNetwork, filter)
  if list == nil then
    return nil
  end
  return list[1] and list[1].size or 0
end

local fluidCache = nil -- name -> amount, filled once per poll when needed

local function readFluid(name)
  if me.getFluidInNetwork then
    local ok, fluid = pcall(me.getFluidInNetwork, name)
    if ok then
      return fluid and fluid.amount or 0
    end
  end
  if not fluidCache then
    local list = call(me.getFluidsInNetwork)
    if not list then
      return nil
    end
    fluidCache = {}
    for _, f in ipairs(list) do
      if f.name then
        fluidCache[f.name] = (fluidCache[f.name] or 0) + (f.amount or 0)
      end
    end
  end
  return fluidCache[name] or 0
end

local function readStock(e)
  if e.kind == "fluid" then
    return readFluid(e.name)
  end
  return readItem(e)
end

--------------------------------------------------------------- targets ----

-- { slot, kind = "item"|"fluid", name, damage, label, min, max, enabled }
local entries = {}

local function sortEntries()
  table.sort(entries, function(a, b) return a.slot < b.slot end)
end

local function loadEntries()
  local f = io.open(CONFIG_FILE, "r")
  if not f then
    return
  end
  local data = serialization.unserialize(f:read("*a") or "")
  f:close()
  if type(data) == "table" then
    for _, e in ipairs(data) do
      if type(e) == "table" and e.slot and e.name and e.min and e.max then
        entries[#entries + 1] = e
      end
    end
  end
  sortEntries()
end

local function saveEntries()
  local plain = {}
  for i, e in ipairs(entries) do
    plain[i] = {
      slot = e.slot, kind = e.kind, name = e.name, damage = e.damage,
      label = e.label, min = e.min, max = e.max, enabled = e.enabled,
    }
  end
  local f = assert(io.open(CONFIG_FILE, "w"))
  f:write(serialization.serialize(plain))
  f:close()
end

local function slotTaken(slot, except)
  for _, e in ipairs(entries) do
    if e.slot == slot and e ~= except then
      return true
    end
  end
  return false
end

-------------------------------------------------------------- control ----

local state = {
  active = nil,    -- entry running
  since = 0,       -- uptime when it started
  paused = false,
  circuit = nil,   -- last circuit read from the repository
  uu = nil,
  machine = nil,   -- "active" / "idle" / nil
}

local function setCircuit(want)
  local current = call(repo.getCircuitConfiguration)
  if current ~= want then
    local ok, err = call(repo.setCircuitConfiguration, want)
    if not ok then
      error("setCircuitConfiguration(" .. want .. ") failed: " .. tostring(err), 0)
    end
    current = want
  end
  state.circuit = current
end

local function describe(e)
  return string.format("slot %d %s", e.slot, e.label or e.name)
end

-- Enabled element with the largest relative deficit below its min.
local function pickNeeded(exclude)
  local best, bestDeficit = nil, 0
  for _, e in ipairs(entries) do
    if e ~= exclude and e.enabled and e.stock and e.stock < e.min then
      local deficit = (e.min - e.stock) / e.min
      if deficit > bestDeficit then
        best, bestDeficit = e, deficit
      end
    end
  end
  return best
end

local function isListed(entry)
  for _, e in ipairs(entries) do
    if e == entry then
      return true
    end
  end
  return false
end

-- Reads stocks, decides, sets the circuit. Returns a log line or nil.
local function update()
  fluidCache = nil
  for _, e in ipairs(entries) do
    e.stock = readStock(e)
  end
  state.uu = UU_FLUID and readFluid(UU_FLUID) or nil
  if controller then
    local active = call(controller.isMachineActive)
    if active == nil then
      state.machine = nil
    else
      state.machine = active and "active" or "idle"
    end
  end

  local now = computer.uptime()
  local previous = state.active
  local active = previous
  local reason = nil

  if state.paused then
    active, reason = nil, "paused"
  elseif active then
    if not isListed(active) or not active.enabled then
      active, reason = nil, "removed / disabled"
    elseif active.stock == nil then
      active, reason = nil, "stock unreadable"
    elseif active.stock >= active.max then
      active, reason = nil, "reached max " .. fmt(active.max)
    elseif MAX_RUN_SECONDS > 0 and now - state.since >= MAX_RUN_SECONDS then
      local other = pickNeeded(active)
      if other then
        active, reason = other, "time slice over"
      end
    end
  end
  if not active and not state.paused then
    active = pickNeeded(nil)
  end

  if active ~= previous then
    state.since = now
  end
  state.active = active
  setCircuit(active and active.slot or -1)

  if active ~= previous then
    local parts = {}
    if previous then
      parts[#parts + 1] = string.format("stop %s (%s)", describe(previous), reason or "-")
    end
    if active then
      parts[#parts + 1] = string.format("start %s (%s < %s)", describe(active), fmt(active.stock), fmt(active.min))
    elseif previous then
      parts[#parts + 1] = "idle"
    end
    return table.concat(parts, ", ")
  end
  return nil
end

local function safeUpdate()
  local ok, result = pcall(update)
  if ok then
    return result
  end
  state.active = nil
  pcall(repo.setCircuitConfiguration, -1)
  return "ERROR: " .. tostring(result)
end

------------------------------------------------------------------- TUI ----

local COLOR = gpu ~= nil and gpu.getDepth() > 1
local WHITE, BLACK = 0xFFFFFF, 0x000000
local GREEN, YELLOW, RED, GREY = 0x55FF55, 0xFFFF55, 0xFF5555, 0x999999

local selected = 1
local scroll = 0
local message = ""

-- Monochrome screens only get black / white (selection = inverted row).
local function colors(fg, bg)
  fg, bg = fg or WHITE, bg or BLACK
  if not COLOR then
    fg = fg == BLACK and BLACK or WHITE
    bg = bg == WHITE and WHITE or BLACK
  end
  gpu.setForeground(fg)
  gpu.setBackground(bg)
end

local function line(y, text, fg, bg)
  local w = gpu.getResolution()
  colors(fg, bg)
  gpu.fill(1, y, w, 1, " ")
  gpu.set(1, y, unicode.sub(text, 1, w))
  colors()
end

local function pad(s, width)
  s = unicode.sub(tostring(s), 1, width)
  return s .. string.rep(" ", width - unicode.len(s))
end

local function stateOf(e)
  if e == state.active then
    return "RUN", GREEN
  elseif not e.enabled then
    return "OFF", GREY
  elseif e.stock == nil then
    return "ERR", RED
  elseif e.stock < e.min then
    return "LOW", YELLOW
  end
  return "OK", WHITE
end

local function amount(e, n)
  return fmt(n) .. (e.kind == "fluid" and " L" or "")
end

local function draw()
  local w, h = gpu.getResolution()
  colors()
  gpu.fill(1, 1, w, h, " ")

  local header = {
    "Elemental Duplicator",
    "circuit " .. ((state.circuit == nil or state.circuit < 0) and "-" or tostring(state.circuit)),
  }
  if state.machine then
    header[#header + 1] = "machine " .. state.machine
  end
  if state.uu then
    header[#header + 1] = "UU " .. fmt(state.uu) .. " L"
  end
  if state.paused then
    header[#header + 1] = "PAUSED"
  end
  line(1, table.concat(header, " | "), state.paused and YELLOW or WHITE)

  local labelWidth = math.max(10, w - 45)
  line(3, " Slot  " .. pad("Element", labelWidth) .. "      Stock       Min       Max  State", GREY)

  local rows = h - 6
  if selected > #entries then
    selected = math.max(1, #entries)
  end
  if selected <= scroll then
    scroll = selected - 1
  elseif selected > scroll + rows then
    scroll = selected - rows
  end

  if #entries == 0 then
    line(4, " No element yet: press [a] to add one.", GREY)
  end
  for row = 1, rows do
    local e = entries[scroll + row]
    if not e then
      break
    end
    local status, fg = stateOf(e)
    local text = string.format(" %4d  %s %10s %9s %9s  %s",
      e.slot, pad(e.label or e.name, labelWidth),
      amount(e, e.stock), amount(e, e.min), amount(e, e.max), status)
    if scroll + row == selected then
      line(3 + row, text, COLOR and fg or BLACK, COLOR and 0x3C3C3C or WHITE)
    else
      line(3 + row, text, fg)
    end
  end

  line(h - 1, message, message:find("^ERROR") and RED or WHITE)
  line(h, "[Up/Down] select [a]dd [e]dit [d]elete [space] on/off [p]ause [q]uit", GREY)
end

-- Reads one line on the message row. Empty input returns `default`.
local function prompt(text, default)
  local _, h = gpu.getResolution()
  local shown = text .. (default ~= nil and ("[" .. tostring(default) .. "] ") or "")
  line(h - 1, shown)
  term.setCursor(unicode.len(shown) + 1, h - 1)
  local input = term.read()
  if input == nil then
    return nil
  end
  input = trim(input)
  if input == "" then
    return default
  end
  return input
end

local function choose(title, list, labelOf)
  if #list <= 1 then
    return list[1]
  end
  local w, h = gpu.getResolution()
  colors()
  gpu.fill(1, 3, w, h - 4, " ")
  line(3, title, GREY)
  local shown = math.min(#list, h - 7)
  for i = 1, shown do
    line(3 + i, string.format(" %2d  %s", i, labelOf(list[i])))
  end
  local index = tonumber(prompt("Number (empty = cancel): ") or "")
  return index and list[index] or nil
end

local function askSlot(default, except)
  local slot = tonumber(prompt("Orb slot / circuit (1-16): ", default) or "")
  if not slot or slot < 1 or slot > 16 or slot % 1 ~= 0 then
    return nil, "slot must be 1-16"
  end
  if slotTaken(slot, except) then
    return nil, "slot " .. slot .. " already used"
  end
  return math.floor(slot)
end

local function askLevels(e, defMin, defMax)
  local unit = e.kind == "fluid" and " (L)" or ""
  local min = parseAmount(prompt("Min" .. unit .. ", start below (e.g. 10k): ", defMin))
  if not min or min < 1 then
    return nil, nil, "invalid min"
  end
  local max = parseAmount(prompt("Max" .. unit .. ", stop at: ", defMax or min * 2))
  if not max or max < min then
    return nil, nil, "max must be >= min"
  end
  return min, max
end

local function findItem(search)
  local name, damage = search:match("^([^:%s]+:[^:%s]+):(%d+)$")
  if name then
    return { name = name, damage = tonumber(damage), label = name .. ":" .. damage }
  end
  local list = call(me.getItemsInNetwork, { label = search }) or {}
  local seen, found = {}, {}
  for _, s in ipairs(list) do
    local key = tostring(s.name) .. ":" .. tostring(s.damage)
    if not seen[key] then
      seen[key] = true
      found[#found + 1] = { name = s.name, damage = s.damage, label = s.label or key }
    end
  end
  return choose("Items labelled '" .. search .. "':", found, function(i)
    return string.format("%s  (%s:%d)", i.label, i.name, i.damage)
  end)
end

local function findFluid(search)
  local needle = search:lower()
  local found = {}
  for _, f in ipairs(call(me.getFluidsInNetwork) or {}) do
    local name = tostring(f.name or "")
    local label = tostring(f.label or name)
    if name:lower():find(needle, 1, true) or label:lower():find(needle, 1, true) then
      found[#found + 1] = { name = name, label = label }
    end
  end
  if #found == 0 and not search:find("%s") then
    return { name = search, label = search } -- unknown to ME yet: take it as a fluid name
  end
  return choose("Fluids matching '" .. search .. "':", found, function(f)
    return string.format("%s  (%s)", f.label, f.name)
  end)
end

local function addEntry()
  local slot, err = askSlot(nil, nil)
  if not slot then
    return err
  end
  local kind = (prompt("[i]tem or [f]luid (gases are fluids): ", "i") or ""):lower()
  kind = kind:sub(1, 1) == "f" and "fluid" or "item"

  local target
  if kind == "item" then
    local search = prompt("Exact item label in ME (e.g. Iridium Dust), or id like gregtech:gt.metaitem.01:2032: ")
    if not search then
      return "cancelled"
    end
    target = findItem(search)
    if not target then
      return "no item '" .. search .. "' in ME: use the id form (NEI shows it with advanced tooltips, F3+H)"
    end
  else
    local search = prompt("Fluid label or name (substring): ")
    if not search then
      return "cancelled"
    end
    target = findFluid(search)
    if not target then
      return "no fluid chosen"
    end
  end

  local e = { slot = slot, kind = kind, name = target.name, damage = target.damage,
    label = target.label, enabled = true }
  local min, max, levelErr = askLevels(e, nil, nil)
  if not min then
    return levelErr
  end
  e.min, e.max = min, max
  entries[#entries + 1] = e
  sortEntries()
  for i, x in ipairs(entries) do
    if x == e then
      selected = i
    end
  end
  saveEntries()
  return "added " .. describe(e)
end

local function editEntry(e)
  local slot, err = askSlot(e.slot, e)
  if not slot then
    return err
  end
  local min, max, levelErr = askLevels(e, e.min, e.max)
  if not min then
    return levelErr
  end
  e.slot, e.min, e.max = slot, min, max
  sortEntries()
  saveEntries()
  return "saved " .. describe(e)
end

local function deleteEntry(e)
  local answer = (prompt("Delete " .. describe(e) .. "? [y/N] ") or ""):lower()
  if answer ~= "y" then
    return "cancelled"
  end
  for i, x in ipairs(entries) do
    if x == e then
      table.remove(entries, i)
      break
    end
  end
  saveEntries()
  return "deleted " .. describe(e)
end

-- Returns false to quit.
local function handleKey(char, code)
  local key = (char and char > 0) and unicode.lower(unicode.char(char)) or ""
  local e = entries[selected]
  if code == keyboard.keys.up then
    selected = math.max(1, selected - 1)
  elseif code == keyboard.keys.down then
    selected = math.min(math.max(1, #entries), selected + 1)
  elseif key == "q" then
    return false
  elseif key == "a" then
    message = addEntry() or ""
    return true, true
  elseif key == "e" and e then
    message = editEntry(e) or ""
    return true, true
  elseif key == "d" and e then
    message = deleteEntry(e) or ""
    return true, true
  elseif key == " " and e then
    e.enabled = not e.enabled
    saveEntries()
    message = describe(e) .. (e.enabled and " enabled" or " disabled")
    return true, true
  elseif key == "p" then
    state.paused = not state.paused
    message = state.paused and "paused: circuit removed" or "resumed"
    return true, true
  end
  return true, false
end

local function runTui()
  local nextPoll = 0
  while true do
    if computer.uptime() >= nextPoll then
      message = safeUpdate() or message
      nextPoll = computer.uptime() + POLL_INTERVAL
    end
    draw()
    local name, _, char, code = event.pull(math.max(0.05, nextPoll - computer.uptime()))
    if name == "interrupted" then
      return
    elseif name == "key_down" then
      local keepGoing, changed = handleKey(char, code)
      if not keepGoing then
        return
      end
      if changed then
        nextPoll = 0 -- apply the change now
      end
    end
  end
end

local function runHeadless()
  log("repository %s, ME %s, %d element(s) from %s",
    repo.address:sub(1, 8), me.address:sub(1, 8), #entries, CONFIG_FILE)
  while true do
    local change = safeUpdate()
    if change then
      log("%s", change)
    end
    os.sleep(POLL_INTERVAL)
  end
end

------------------------------------------------------------------ main ----

loadEntries()

local ok, err = pcall(HEADLESS and runHeadless or runTui)

if CLEAR_ON_EXIT then
  pcall(repo.setCircuitConfiguration, -1)
end
if not HEADLESS then
  colors()
  term.clear()
end
if not ok and err ~= "interrupted" then
  io.stderr:write(tostring(err) .. "\n")
end
