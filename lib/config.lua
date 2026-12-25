-- config.lua
-- Local settings of a script, in /home/<script>/<script>.cfg. This file is
-- never touched by updates; <script>.cfg.example documents every option.
--
-- The .cfg is Lua: one `OPTION = value` per line, with `sides` available.
-- Options named *_SIDE or *_SIDES also accept side names: "top".
-- Options left out keep their default value.

local sides = require("sides")

local config = {}

local HOME = "/home/"

local OPTIONAL = {}

-- Declares an option that may be unset: nil by default, or disabled with
-- `OPTION = false`.
function config.optional(default)
  return { kind = OPTIONAL, default = default }
end

-- Path of a file of the script's folder.
function config.path(name, extension)
  return HOME .. name .. "/" .. name .. extension
end

-- Side number of a name or number, or a table of them. nil when invalid.
local function toSide(value)
  if type(value) == "table" then
    local result = {}
    for key, side in pairs(value) do
      result[key] = toSide(side)
      if not result[key] then
        return nil
      end
    end
    return result
  end
  if type(value) == "string" then
    value = sides[value:lower()]
  end
  return type(value) == "number" and value >= 0 and value <= 5 and value or nil
end

-- Returns the options: `defaults` overridden by the .cfg. Unknown options and
-- values of the wrong type are errors, to catch typos.
function config.load(name, defaults)
  local values = {}
  for option, default in pairs(defaults) do
    if type(default) == "table" and default.kind == OPTIONAL then
      default = default.default
    end
    values[option] = default
  end

  local path = config.path(name, ".cfg")
  local file = io.open(path, "r")
  if not file then
    return values
  end
  local text = file:read("*a") or ""
  file:close()

  -- OpenOS wraps load(): it reads `load` from the environment, and forwards
  -- assignments through a function of its own. Hence the first test below, and
  -- the error level 3 to blame the line of the .cfg.
  local env = setmetatable({}, {
    __index = function(_, key)
      if key == "load" then
        return nil
      elseif key == "sides" then
        return setmetatable({}, { __index = function(_, side)
          local value = sides[side]
          if value == nil then
            error("unknown side '" .. tostring(side) .. "'", 2)
          end
          return value
        end })
      end
      error("unknown name '" .. tostring(key) .. "' (text needs quotes)", 2)
    end,
    __newindex = function(_, option, value)
      local default = defaults[option]
      if default == nil then
        error("unknown option " .. tostring(option) .. ", see " .. name .. ".cfg.example", 3)
      end
      if value and option:find("_SIDES?$") then
        value = toSide(value)
        if not value then
          error(option .. ": use bottom, top, north, south, west or east", 3)
        end
      end
      if type(default) == "table" and default.kind == OPTIONAL then
        values[option] = value or nil
      elseif type(value) ~= type(default) then
        error(string.format("%s must be a %s", option, type(default)), 3)
      else
        values[option] = value
      end
    end,
  })
  local chunk, err = load(text, "=" .. path, "t", env)
  local ok = chunk ~= nil
  if chunk then
    ok, err = pcall(chunk)
  end
  if not ok then
    error(tostring(err), 0)
  end
  return values
end

return config
