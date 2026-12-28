-- tui.lua
-- Terminal UI shared by all scripts: main loop with keyboard, screen lines,
-- log, one-shot alerts, prompts and menus. Without a screen, or in headless
-- mode, the same loop runs and the log goes to stdout.
--
-- A program drives one screen, so the state lives in the module; tui.run
-- resets it.

local component = require("component")
local computer = require("computer")
local event = require("event")
local term = require("term")
local unicode = require("unicode")

local tui = {}

tui.WHITE, tui.BLACK, tui.GREY = 0xFFFFFF, 0x000000, 0x999999
tui.GREEN, tui.YELLOW, tui.RED = 0x55FF55, 0xFFFF55, 0xFF5555
local SELECTED = 0x3C3C3C

local LOG_SIZE = 50 -- lines kept for the screen

------------------------------------------------------------------ text ----

-- 1234567 -> "1.23M"
function tui.fmt(n)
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
  return string.format("%d", math.floor(n))
end

-- "1500", "10k", "2.5M", "1G" -> integer, nil if invalid.
function tui.parseAmount(s)
  s = tostring(s or ""):gsub("%s", ""):lower()
  local num, suffix = s:match("^([%d%.]+)([kmg]?)$")
  local value = tonumber(num or "")
  if not value then
    return nil
  end
  local mul = ({ [""] = 1, k = 1e3, m = 1e6, g = 1e9 })[suffix]
  return math.floor(value * mul + 0.5)
end

function tui.pad(s, width)
  s = unicode.sub(tostring(s), 1, width)
  return s .. string.rep(" ", width - unicode.len(s))
end

---------------------------------------------------------------- screen ----

local gpu = nil      -- nil while no screen is in use
local color = false
local background = tui.BLACK
local drawn, width, height = {}, 0, 0

-- Makes the next draw send every line again.
local function invalidate()
  drawn, width, height = {}, 0, 0
end

function tui.size()
  return width, height
end

-- Draws one full line. Unchanged lines are not sent to the screen again.
-- Monochrome screens get white on black, inverted when selected.
function tui.line(y, text, fg, selected)
  fg = fg or tui.WHITE
  local key = tostring(fg) .. (selected and "*" or "|") .. text
  if drawn[y] == key then
    return
  end
  drawn[y] = key
  if color then
    gpu.setForeground(fg)
    gpu.setBackground(selected and SELECTED or background)
  else
    gpu.setForeground(selected and tui.BLACK or tui.WHITE)
    gpu.setBackground(selected and tui.WHITE or tui.BLACK)
  end
  gpu.set(1, y, tui.pad(text, width))
end

local function resetColors()
  gpu.setForeground(tui.WHITE)
  gpu.setBackground(tui.BLACK)
end

local function beginDraw()
  local w, h = gpu.getResolution()
  if w ~= width or h ~= height then
    invalidate()
    width, height = w, h
    resetColors()
    gpu.fill(1, 1, w, h, " ")
  end
end

------------------------------------------------------------------- log ----

local logLines = {} -- { text, color }, oldest first
local alerts = {}

local function writeLog(fg, fmt, ...)
  local text = string.format("[%7.1f] " .. fmt, computer.uptime(), ...)
  if not gpu then
    print(text)
    return
  end
  logLines[#logLines + 1] = { text, fg }
  if #logLines > LOG_SIZE then
    table.remove(logLines, 1)
  end
end

function tui.log(fmt, ...)
  writeLog(tui.WHITE, fmt, ...)
end

function tui.error(fmt, ...)
  writeLog(tui.RED, fmt, ...)
end

-- Logs a warning and beeps, once until tui.clearAlert(key).
function tui.alert(key, fmt, ...)
  if alerts[key] then
    return
  end
  alerts[key] = true
  writeLog(tui.YELLOW, "WARNING: " .. fmt, ...)
  computer.beep(1000, 0.3)
end

-- Without a key, clears all alerts.
function tui.clearAlert(key)
  if key == nil then
    alerts = {}
  else
    alerts[key] = nil
  end
end

-- Shows the newest log lines between two rows.
function tui.drawLog(from, to)
  local first = math.max(1, #logLines - (to - from))
  for y = from, to do
    local entry = logLines[first + y - from]
    tui.line(y, entry and entry[1] or "", entry and entry[2])
  end
end

----------------------------------------------------------------- input ----

-- Reads one line on the row above the last one. Empty input returns
-- `default`, a cancelled one nil. The main loop waits meanwhile.
function tui.prompt(text, default)
  beginDraw()
  local shown = text .. (default ~= nil and ("[" .. tostring(default) .. "] ") or "")
  tui.line(height - 1, shown)
  resetColors()
  term.setCursor(unicode.len(shown) + 1, height - 1)
  local input = term.read()
  invalidate()
  if not input then
    return nil
  end
  input = input:gsub("^%s+", ""):gsub("%s+$", "")
  if input == "" then
    return default
  end
  return input
end

-- Numbered menu from row 3. Returns the chosen element, nil if cancelled;
-- a single element is returned without asking.
function tui.choose(title, list, labelOf)
  if #list <= 1 then
    return list[1]
  end
  beginDraw()
  for y = 3, height - 2 do
    tui.line(y, "")
  end
  tui.line(3, title, tui.GREY)
  for i = 1, math.min(#list, height - 7) do
    tui.line(3 + i, string.format(" %2d  %s", i, labelOf(list[i])))
  end
  local index = tonumber(tui.prompt("Number (empty = cancel): ") or "")
  return index and list[index] or nil
end

------------------------------------------------------------------ loop ----

function tui.interrupted(err)
  return tostring(err):find("interrupted", 1, true) ~= nil
end

-- Runs until the user quits (q, Ctrl+Alt+C). `app`:
--   headless      true: no screen
--   background    optional background color on color screens
--   poll          seconds between two ticks
--   tick()        the control step; an error stops the program
--   draw(w, h)    draws all lines with tui.line
--   key(k, code)  optional, k = lowercase character or ""; returns true to
--                 tick right away
--   touch(x, y)   optional, primary click on this screen; true ticks immediately
function tui.run(app)
  logLines, alerts = {}, {}
  invalidate()
  gpu = not app.headless and component.isAvailable("gpu") and component.gpu or nil
  if gpu and not gpu.getScreen() then
    gpu = nil
  end
  color = gpu ~= nil and gpu.getDepth() > 1
  background = color and app.background or tui.BLACK

  local function loop()
    local nextTick = 0
    while true do
      if computer.uptime() >= nextTick then
        app.tick()
        nextTick = computer.uptime() + app.poll
      end
      local wait = math.max(0.05, nextTick - computer.uptime())
      if not gpu then
        os.sleep(wait)
      else
        beginDraw()
        app.draw(width, height)
        local name, address, char, code, button = event.pull(wait)
        if name == "interrupted" then
          return
        elseif name == "touch" and app.touch and button == 0 and address == gpu.getScreen() then
          if app.touch(math.floor(char), math.floor(code)) then
            nextTick = 0
          end
        elseif name == "key_down" then
          local key = (char and char > 0) and unicode.lower(unicode.char(char)) or ""
          if key == "q" then
            return
          elseif app.key and app.key(key, code) then
            nextTick = 0
          end
        end
      end
    end
  end

  local ok, err = pcall(loop)
  if gpu then
    resetColors()
    term.clear()
    gpu = nil
  end
  if not ok and not tui.interrupted(err) then
    io.stderr:write(tostring(err) .. "\n")
  end
end

return tui
