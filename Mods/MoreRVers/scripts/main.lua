-- MoreRVers - main.lua
-- Host-side UE4SS Lua mod that raises the multiplayer cap of RV There Yet?
--
-- Based on MoreRVers by Zzi (MIT). The Default__GameSession approach comes from
-- Gidan95's fix for game 1.4 (PR 19); re-checked and adapted for 1.5.
--
-- How game 1.5 (UE 5.6, build 27228183) uses the cap:
--   Engine default, /Script/Engine.Default__GameSession.MaxPlayers:
--     * network PreLogin       rejects with "Session is full."
--     * UpdateSessionSettings  total slots of the online session
--   Live session, RGGameSession.MaxPlayers:
--     * Login                  rejects with "Server full."
--     * UpdateSessionSettings  advertised NumPlayers/OpenSlots
--   Both have to be raised; either one alone still blocks the 5th player.
--
-- Crossplay: sessions are created with a hard-coded 4 slots and then updated with
-- the value above. The update goes to Steam lobbies and to Epic (EOS) sessions
-- alike, and all checks run on the host, so nothing is needed on the client side.
-- This mod deliberately does not touch the game's crossplay or privacy settings.

local VERSION = "1.2.0"
local HARD_MAX = 24
local DEFAULT_CAP = 8
local SESSION_CDO_PATH = "/Script/Engine.Default__GameSession"

local function log(level, msg)
  print(string.format("[MoreRVers] [%s] %s\n", level, tostring(msg)))
end

----------------------------------------------------------------------------
-- Config
----------------------------------------------------------------------------

local function script_dir()
  local src = debug.getinfo(1, "S").source or ""
  return (src:gsub("^@", ""):gsub("\\", "/")):match("^(.*/)")
end

local function read_cap()
  local dir = script_dir()
  local path = dir and (dir .. "../config.ini")
  local file = path and io.open(path, "r")
  if not file then
    log("WARN", "Could not open config.ini; using MaxPlayers = " .. DEFAULT_CAP)
    return DEFAULT_CAP
  end
  local value
  for line in file:lines() do
    line = line:gsub("^\239\187\191", ""):gsub("%s*[;#].*$", "") -- BOM, comments
    local key, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
    if key and key:lower() == "maxplayers" then
      value = tonumber(v)
      break
    end
  end
  file:close()
  if not value then
    log("WARN", "No valid MaxPlayers in config.ini; using " .. DEFAULT_CAP)
    return DEFAULT_CAP
  end
  return math.max(1, math.min(HARD_MAX, math.floor(value)))
end

local CAP = read_cap()

----------------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------------

local function is_valid(obj)
  if obj == nil then return false end
  local ok, res = pcall(function() return obj:IsValid() end)
  return ok and res == true
end

local function name_of(obj)
  local ok, n = pcall(function() return obj:GetFullName() end)
  return ok and n or "<object>"
end

-- Returns the property only if it has the expected Lua type, otherwise nil.
local function read(obj, prop, kind)
  local ok, v = pcall(function() return obj[prop] end)
  if ok and type(v) == kind then return v end
  return nil
end

-- Writes obj[prop] = value and reads it back. Returns true if the value stuck.
local function write_int(obj, prop, value, why)
  local before = read(obj, prop, "number")
  if before == nil then
    log("WARN", string.format("%s is not readable on %s (%s)", prop, name_of(obj), why))
    return false
  end
  if before == value then return true end
  local ok, err = pcall(function() obj[prop] = value end)
  local after = read(obj, prop, "number")
  if ok and after == value then
    log("INFO", string.format("%s %d -> %d (%s) %s", prop, before, value, why, name_of(obj)))
    return true
  end
  log("WARN", string.format("Failed to set %s on %s (%s): %s", prop, name_of(obj), why,
    tostring(err or ("read back " .. tostring(after)))))
  return false
end

local function safe(why, fn)
  local ok, err = pcall(fn)
  if not ok then log("ERROR", "[" .. why .. "] " .. tostring(err)) end
end

----------------------------------------------------------------------------
-- Patching
----------------------------------------------------------------------------

local default_patched = false

local function patch_default(why)
  local cdo = StaticFindObject(SESSION_CDO_PATH)
  if not is_valid(cdo) then return false end
  local ok = write_int(cdo, "MaxPlayers", CAP, why)
  if ok and not default_patched then
    default_patched = true
    log("INFO", "Session cap is now " .. CAP .. " players")
  end
  return ok
end

-- Live session, plus the default object of its own (sub)class.
local function patch_session(session, why)
  if not is_valid(session) then return end
  write_int(session, "MaxPlayers", CAP, why)
  local ok, cdo = pcall(function() return session:GetClass():GetCDO() end)
  if ok and is_valid(cdo) then
    write_int(cdo, "MaxPlayers", CAP, why .. "/class default")
  end
end

-- A level can carry its own limit (-1 = none). Only ever raise it.
local function patch_world_settings(why)
  for _, ws in ipairs(FindAllOf("RGWorldSettings") or {}) do
    if is_valid(ws) then
      local v = read(ws, "MaxPlayersOverride", "number")
      if v and v > 0 and v < CAP then
        write_int(ws, "MaxPlayersOverride", CAP, why)
      end
    end
  end
end

local function patch_all(why)
  patch_default(why)
  for _, s in ipairs(FindAllOf("GameSession") or {}) do patch_session(s, why) end
  patch_world_settings(why)
end

----------------------------------------------------------------------------
-- Triggers
----------------------------------------------------------------------------

-- 1) Startup. Retry until the engine's default object exists.
safe("startup", function()
  if patch_default("startup") then return end
  local queued = false
  LoopAsync(1000, function()
    if default_patched then return true end -- stops the loop
    if not queued then
      queued = true
      ExecuteInGameThread(function()
        safe("startup retry", function() patch_default("startup retry") end)
        queued = false
      end)
    end
    return false
  end)
end)

-- 2) A session actor is spawned (hosting, map travel), before it initializes.
safe("register NotifyOnNewObject", function()
  NotifyOnNewObject("/Script/Engine.GameSession", function(session)
    safe("new GameSession", function()
      patch_default("session spawned")
      patch_session(session, "session spawned")
    end)
  end)
end)

-- 3) The game mode finished initializing (the session's InitOptions has run).
safe("register InitGameState hook", function()
  RegisterInitGameStatePostHook(function(ctx)
    safe("game initialized", function()
      local gm = ctx:get()
      patch_default("game initialized")
      if is_valid(gm) then patch_session(gm.GameSession, "game initialized") end
    end)
  end)
end)

-- 4) A map finished loading (its world settings exist now). Must return nothing,
--    otherwise UE4SS would override the engine's own LoadMap result.
safe("register LoadMap hook", function()
  RegisterLoadMapPostHook(function()
    safe("map loaded", function() patch_all("map loaded") end)
  end)
end)

----------------------------------------------------------------------------
-- Status: F9 in game, or "morervers" in the console. Read-only.
----------------------------------------------------------------------------

local function status()
  log("INFO", "---- status: v" .. VERSION .. ", target MaxPlayers = " .. CAP)

  local cdo = StaticFindObject(SESSION_CDO_PATH)
  local enforced = is_valid(cdo) and read(cdo, "MaxPlayers", "number") or nil
  log(enforced == CAP and "INFO" or "WARN", "enforced cap = " .. tostring(enforced))

  local live = 0
  for _, s in ipairs(FindAllOf("GameSession") or {}) do
    if is_valid(s) then
      live = live + 1
      log("INFO", "live session MaxPlayers = " .. tostring(read(s, "MaxPlayers", "number")) .. "  " .. name_of(s))
    end
  end
  if live == 0 then log("INFO", "no live session (host a game first)") end

  for _, gs in ipairs(FindAllOf("RGGameState") or {}) do
    if is_valid(gs) then
      local crossplay = read(gs, "bIsUsingCrossplay", "boolean")
      local ok, players = pcall(function() return #gs.PlayerArray end)
      log("INFO", string.format("players = %s, crossplay = %s",
        ok and tostring(players) or "?", crossplay == nil and "?" or tostring(crossplay)))
    end
  end
end

safe("register F9", function()
  RegisterKeyBind(Key.F9, function()
    ExecuteInGameThread(function() safe("status", status) end)
  end)
end)

safe("register console command", function()
  RegisterConsoleCommandHandler("morervers", function()
    safe("status", status)
    return true
  end)
end)

log("INFO", "v" .. VERSION .. " loaded. Target MaxPlayers = " .. CAP .. " (F9 = status)")
