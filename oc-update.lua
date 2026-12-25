-- oc-update.lua
-- Installs the scripts of github.com/Elyspio/gtnh-oc-scripts and keeps them up
-- to date. Needs an internet card.
--
-- Usage:
--   oc-update                          state of the installed scripts
--   oc-update install <script> [args]  download it and start it on boot;
--                                      <script> is a name or a water tier (1-8)
--   oc-update update                   download what changed
--   oc-update boot <script> [args]     update, then run it (used by .shrc)
--
-- Each script is a folder of the repository, copied to /home/<script>/; lib/
-- goes to /home/lib/. GitHub gives the hash of every file, compared to the
-- one of the last download: any push to main is an update.
--
-- <script>.cfg is created from <script>.cfg.example when missing, and never
-- changed afterwards. Files are replaced only once they are all downloaded
-- and checked, so a failed update leaves the installed version untouched.

local component = require("component")
local computer = require("computer")
local filesystem = require("filesystem")
local serialization = require("serialization")
local shell = require("shell")

local REPOSITORY = "Elyspio/gtnh-oc-scripts"
local BRANCH = "main"

local HOME = "/home/"
local SELF = "oc-update.lua"
local STATE_FILE = HOME .. ".oc-update"
local SHRC = HOME .. ".shrc"
local TIMEOUT = 20 -- seconds without data before a download is given up

-- Water tiers accepted by `install` in place of a name.
local WATER_TIERS = 8
local TIER_SCRIPTS = {
  [3] = "flocculation",
  [4] = "ph-neutralizer",
  [5] = "plasma-heater",
  [6] = "uv-treatment",
  [7] = "degasser",
}

----------------------------------------------------------------- files ----

local function readFile(path)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local text = file:read("*a")
  file:close()
  return text or ""
end

local function writeFile(path, text)
  local file, reason = io.open(path, "wb")
  if not file then
    error("cannot write " .. path .. ": " .. tostring(reason), 0)
  end
  local ok, writeReason = file:write(text)
  file:close()
  if not ok then
    error("cannot write " .. path .. ": " .. tostring(writeReason), 0)
  end
end

-- { commit, scripts = { [name] = true }, files = { [repo path] = sha } }
local function loadState()
  local state = serialization.unserialize(readFile(STATE_FILE) or "")
  if type(state) ~= "table" then
    state = {}
  end
  state.scripts = state.scripts or {}
  state.files = state.files or {}
  return state
end

local function saveState(state)
  writeFile(STATE_FILE, serialization.serialize(state))
end

local function sortedKeys(t)
  local keys = {}
  for key in pairs(t) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  return keys
end

---------------------------------------------------------------- github ----

local function download(url, accept)
  if not component.isAvailable("internet") then
    error("no internet card", 0)
  end
  local request, reason = component.internet.request(url, nil,
    { ["User-Agent"] = "gtnh-oc-scripts", ["Accept"] = accept or "*/*" })
  if not request then
    error(tostring(reason), 0)
  end

  local chunks = {}
  local deadline = computer.uptime() + TIMEOUT
  while true do
    local ok, data, readReason = pcall(request.read)
    if not ok or (data == nil and readReason) then
      pcall(request.close)
      error(tostring(ok and readReason or data), 0)
    elseif data == nil then
      break
    elseif #data > 0 then
      chunks[#chunks + 1] = data
      deadline = computer.uptime() + TIMEOUT
    elseif computer.uptime() > deadline then
      pcall(request.close)
      error("timeout on " .. url, 0)
    else
      os.sleep(0.05)
    end
  end
  request.close()
  return table.concat(chunks)
end

-- Last commit, and its files: { [path] = { sha, size } }.
local function readRemote()
  local api = "https://api.github.com/repos/" .. REPOSITORY
  local answer = download(api .. "/commits/" .. BRANCH, "application/vnd.github.sha")
  local commit = answer:match("^%x+$") or answer:match('"sha"%s*:%s*"(%x+)"')
  if not commit then
    error("unexpected answer from GitHub", 0)
  end
  local files = {}
  for entry in download(api .. "/git/trees/" .. commit .. "?recursive=1"):gmatch("{[^{}]*}") do
    if entry:match('"type"%s*:%s*"blob"') then
      local path = entry:match('"path"%s*:%s*"([^"]+)"')
      files[path] = {
        sha = entry:match('"sha"%s*:%s*"(%x+)"'),
        size = tonumber(entry:match('"size"%s*:%s*(%d+)')),
      }
    end
  end
  if not files[SELF] then
    error("unexpected file list from GitHub", 0)
  end
  return { commit = commit, files = files }
end

local function isScript(remote, name)
  return remote.files[name .. "/" .. name .. ".lua"] ~= nil
end

local function availableScripts(remote)
  local names = {}
  for path in pairs(remote.files) do
    local folder, file = path:match("^([^/]+)/([^/]+)%.lua$")
    if folder and folder == file then
      names[folder] = true
    end
  end
  return sortedKeys(names)
end

-- "3 flocculation, 4 ph-neutralizer, ..., elemental-duplicator"
local function describeScripts(remote)
  local labels, numbered = {}, {}
  for tier = 1, WATER_TIERS do
    local name = TIER_SCRIPTS[tier]
    if name and isScript(remote, name) then
      labels[#labels + 1] = tier .. " " .. name
      numbered[name] = true
    end
  end
  for _, name in ipairs(availableScripts(remote)) do
    if not numbered[name] then
      labels[#labels + 1] = name
    end
  end
  return table.concat(labels, ", ")
end

--------------------------------------------------------------- updates ----

-- Is this repository path installed on this computer?
local function isInstalled(state, path)
  local folder = path:match("^([^/]+)/")
  return path == SELF or folder == "lib" or (folder ~= nil and state.scripts[folder] == true)
end

local function listChanges(state, remote)
  local changed, removed = {}, {}
  for path, file in pairs(remote.files) do
    if isInstalled(state, path)
      and (state.files[path] ~= file.sha or not filesystem.exists(HOME .. path)) then
      changed[#changed + 1] = path
    end
  end
  for path in pairs(state.files) do
    if not remote.files[path] then
      removed[#removed + 1] = path
    end
  end
  table.sort(changed)
  table.sort(removed)
  return changed, removed
end

-- Downloads to <file>.new and checks: size, and syntax of Lua files.
local function fetch(remote, path)
  local text = download(string.format("https://raw.githubusercontent.com/%s/%s/%s",
    REPOSITORY, remote.commit, path))
  if #text ~= remote.files[path].size then
    error(string.format("%s: got %d bytes instead of %d", path, #text, remote.files[path].size), 0)
  end
  if path:match("%.lua$") then
    local chunk, reason = load(text, "=" .. path, "t", {})
    if not chunk then
      error("invalid file, " .. tostring(reason), 0)
    end
  end
  local folder = filesystem.path(HOME .. path)
  if not filesystem.exists(folder) then
    local ok, reason = filesystem.makeDirectory(folder)
    if not ok then
      error("cannot create " .. folder .. ": " .. tostring(reason), 0)
    end
  end
  writeFile(HOME .. path .. ".new", text)
end

local function createConfigs(state)
  for name in pairs(state.scripts) do
    local path = HOME .. name .. "/" .. name .. ".cfg"
    if not filesystem.exists(path) then
      local template = readFile(path .. ".example")
      if template then
        writeFile(path, template)
        print("created " .. path .. ", edit it to change the settings")
      end
    end
  end
end

-- Brings every installed file to the remote version. Raises an error, with
-- nothing replaced, when a download fails.
local function update(state, remote)
  local changed, removed = listChanges(state, remote)
  local ok, reason = pcall(function()
    for _, path in ipairs(changed) do
      print("downloading " .. path)
      fetch(remote, path)
    end
  end)
  if not ok then
    for _, path in ipairs(changed) do
      if filesystem.exists(HOME .. path .. ".new") then
        filesystem.remove(HOME .. path .. ".new")
      end
    end
    error(reason, 0)
  end

  for _, path in ipairs(changed) do
    if filesystem.exists(HOME .. path) then
      filesystem.remove(HOME .. path)
    end
    local renamed, renameReason = filesystem.rename(HOME .. path .. ".new", HOME .. path)
    if not renamed then
      error("cannot replace " .. path .. ": " .. tostring(renameReason), 0)
    end
    state.files[path] = remote.files[path].sha
    -- A library already loaded since the boot would hide the new one.
    local lib = path:match("^lib/(.+)%.lua$")
    if lib then
      package.loaded[lib] = nil
    end
  end
  for _, path in ipairs(removed) do
    filesystem.remove(HOME .. path)
    state.files[path] = nil
  end
  state.commit = remote.commit
  saveState(state)
  createConfigs(state)
  return #changed + #removed
end

-------------------------------------------------------------- commands ----

-- Starts `name` on boot, instead of any other script of the repository.
local function writeShrc(remote, name, args)
  local known = {}
  for _, script in ipairs(availableScripts(remote)) do
    known[script] = true
  end
  local lines = {}
  for line in ((readFile(SHRC) or "") .. "\n"):gmatch("([^\n]*)\n") do
    local command = line:match("^%s*(%S+)") or ""
    local script = command:gsub("^/home/", ""):gsub("%.lua$", "")
    local alias = line:match("^%s*alias%s+([^=%s]+)=")
    if known[script] or script == "oc-update" then
      print(".shrc: replaced `" .. line .. "`")
    elseif line ~= "" and not (alias and known[alias]) then
      lines[#lines + 1] = line
    end
  end
  for _, script in ipairs(sortedKeys(loadState().scripts)) do
    lines[#lines + 1] = string.format("alias %s=%s%s/%s.lua", script, HOME, script, script)
  end
  lines[#lines + 1] = table.concat({ HOME .. SELF, "boot", name, table.unpack(args) }, " ")
  writeFile(SHRC, table.concat(lines, "\n") .. "\n")
end

local function install(name, args)
  local remote = readRemote()
  local tier = tonumber(name)
  if tier then
    name = TIER_SCRIPTS[tier]
    if not name then
      error(string.format("no script for water tier %s, available: %s", tier,
        describeScripts(remote)), 0)
    end
  end
  if not name or not isScript(remote, name) then
    error("usage: oc-update install <name or water tier>, with one of: "
      .. describeScripts(remote), 0)
  end
  local state = loadState()
  state.scripts[name] = true
  update(state, remote)
  writeShrc(remote, name, args)
  print(string.format("%s installed (%s), started on the next boot.", name, remote.commit:sub(1, 7)))
  print(string.format("Run it now with: %s%s/%s.lua", HOME, name, name))
end

local function check()
  local state = loadState()
  local remote = readRemote()
  print(string.format("installed %s, latest %s", (state.commit or "nothing"):sub(1, 7),
    remote.commit:sub(1, 7)))
  local changed, removed = listChanges(state, remote)
  for _, path in ipairs(changed) do
    print("  outdated  " .. path)
  end
  for _, path in ipairs(removed) do
    print("  removed   " .. path)
  end
  if #changed + #removed == 0 then
    print("  up to date")
  end
  print("scripts: " .. table.concat(sortedKeys(state.scripts), ", "))
  print("available: " .. describeScripts(remote))
end

local function runUpdate(name)
  local state = loadState()
  if name then
    state.scripts[name] = true
  end
  local count = update(state, readRemote())
  print(count == 0 and "up to date" or count .. " file(s) updated")
end

-- Whatever happens to the update, the installed version is started.
local function boot(name, args)
  local ok, reason = pcall(runUpdate, name)
  if not ok then
    io.stderr:write("update skipped: " .. tostring(reason) .. "\n")
  end
  local path = HOME .. name .. "/" .. name .. ".lua"
  local started, runReason = shell.execute(path, nil, table.unpack(args))
  if not started and runReason then
    io.stderr:write(tostring(runReason) .. "\n")
  end
end

local command = ...
local rest = { select(2, ...) }
local name = table.remove(rest, 1)

local ok, reason
if command == nil or command == "check" then
  ok, reason = pcall(check)
elseif command == "install" then
  ok, reason = pcall(install, name, rest)
elseif command == "update" then
  ok, reason = pcall(runUpdate)
elseif command == "boot" and name then
  ok, reason = pcall(boot, name, rest)
else
  ok, reason = false, "usage: oc-update [check | install <script> | update | boot <script>]"
end
if not ok then
  io.stderr:write(tostring(reason) .. "\n")
end
