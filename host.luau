--!strict
-- The alarm's host half: it listens for the agents in this machine's Tern panes. Nothing else wakes a sleeping Claude
-- Code, Codex or Antigravity session in Tern: their own watchdogs run inside their turns and are easily left unarmed.
-- On each machine where the plugin is installed (this Mac, a remote host), one `watchdog-exit` per such seat runs as
-- the plugin's child while nobody else listens to the seat; what it prints is kept in this machine's tern.kv until a
-- window attached to the machine hands it to the pane's agent once it is idle (alarm.luau). It runs in the session
-- daemon, so the seats are heard while no window shows the machine, and the frames wait for one.
-- Pi/omp and OpenCode hear their frames themselves; seats of the bridge's orchestrator and subagents' seats are left
-- alone, as the BB plugin (iskron-ai/skills, extensions/bb-iskron) leaves them. Nothing here writes to the graph.
local tern = require("tern")
local NODE = require("./nodepath")

type Place = {
	name: string, realm: string, karta: string?, listening: boolean, satellite: boolean, orchestra: boolean?, key: string?,
}
-- `pane`: this machine's id of the Tern pane the session's harness runs in (its TERN_PANE), nil outside Tern.
type Session = { harness: string, attached: boolean, pane: number?, places: { Place } }
type Seat = { key: string, name: string, realm: string, karta: string, pane: number }
-- `stopped`: the alarm ended it (seat gone, alarm off), so its end is no failure and is not re-armed.
type Watcher = { seat: Seat, child: Child?, out: { string }, note: string?, stopped: boolean? }
-- A frame printed by a watchdog and not yet taken by the agent; `pane` is where its seat was when it came.
type Kept = { key: string, name: string, realm: string, karta: string, pane: number?, text: string, at: number }

local HELPER = tern.plugin.dir .. "/iskron.mjs"
local BRIDGE = tern.getenv("ISKRON_BRIDGE_PATH") or ""
if BRIDGE == "" then
	BRIDGE = (tern.getenv("HOME") or "") .. "/.iskron-bridge/iskron-bridge.mjs"
end
-- Seconds before another try after a watchdog ended without a frame (a lost seat, the daemon restarting).
local BACKOFF = { 2, 5, 15, 30 }
-- A frame the watchdog printed re-arms it at once: the bridge marks what comes with nobody listening as stale.
local REARM_MS = 250
-- How often the bridge's sessions are read (local, no Iskron usage).
local READ_MS = 15000

local off = false
local watchers: { [string]: Watcher } = {}
local failures: { [string]: number } = {}
local retry_at: { [string]: number } = {}
local seats: { [string]: Seat } = {}
local kept: { Kept } = {}
local last_error: string? = nil
local reading = false

local function load(key: string): any
	local ok, value = pcall(tern.kv.get, key)
	return if ok then value else nil
end

local function save(key: string, value: any)
	pcall(tern.kv.set, key, value)
end

-- Pids of running watchdogs with their seats, so a reloaded plugin takes what a previous one's child printed.
local function remember(pid: number, seat: Seat?)
	local pids = load("alarm_pids")
	if type(pids) ~= "table" then
		pids = {}
	end
	pids[tostring(pid)] = seat
	save("alarm_pids", pids)
end

local function trim(s: string): string
	return string.match(s, "^%s*(.-)%s*$") or ""
end

local function hears_itself(harness: string): boolean
	return string.find(harness, "^opencode") ~= nil or harness == "pi" or string.find(harness, "^pi%-") ~= nil
end

local function keep(seat: Seat, text: string)
	table.insert(kept, {
		key = seat.key, name = seat.name, realm = seat.realm, karta = seat.karta, pane = seat.pane, text = text, at = os.time(),
	})
	save("alarm_kept", kept)
end

local spawn: (seat: Seat) -> ()

local function finished(w: Watcher, status: number)
	local key = w.seat.key
	if watchers[key] == w then
		watchers[key] = nil
	end
	if w.child then
		remember((w.child :: Child).pid, nil)
	end
	local text = trim(table.concat(w.out, "\n"))
	if text ~= "" then
		keep(w.seat, text)
	end
	if w.stopped then
		return
	end
	if status == 0 and text ~= "" then
		failures[key] = 0
		tern.timer(REARM_MS, function(_cx: any)
			local seat = seats[key]
			if seat and not off and not watchers[key] then
				spawn(seat)
			end
		end)
	else
		local n = (failures[key] or 0) + 1
		failures[key] = n
		retry_at[key] = os.time() + BACKOFF[math.min(n, #BACKOFF)]
		last_error = w.seat.name .. ": " .. (w.note or ("сторож вышел с кодом " .. tostring(status)))
	end
end

spawn = function(seat: Seat)
	local w: Watcher = { seat = seat, out = {} }
	watchers[seat.key] = w
	local ok, child = pcall(tern.process.spawn, { NODE, BRIDGE, "watchdog-exit", seat.key, "--lang", "ru" }, {
		stdout = function(line: string)
			table.insert(w.out, line)
		end,
		stderr = function(line: string)
			if trim(line) ~= "" then
				w.note = trim(line)
			end
		end,
		exit = function(r: SpawnExit, _cx: any)
			finished(w, r.status)
		end,
	})
	if not ok then
		watchers[seat.key] = nil
		retry_at[seat.key] = os.time() + BACKOFF[#BACKOFF]
		last_error = "не запустить сторожа: " .. tostring(child)
		return
	end
	w.child = child
	remember(child.pid, seat)
end

local function stop(w: Watcher)
	w.stopped = true
	if w.child then
		pcall(function()
			(w.child :: Child):kill("terminate")
		end)
	end
end

local function live_panes(): { [number]: PaneInfo }
	local by_id: { [number]: PaneInfo } = {}
	local ok, list = pcall(tern.pane.list)
	if ok then
		for _, p in list do
			by_id[p.pane] = p
		end
	end
	return by_id
end

-- The seats of agents in this machine's Tern panes that the alarm wakes, from the bridge's sessions: watchdogs start
-- for the ones nobody listens to and stop for seats that are gone.
local function sync(sessions: { Session })
	local panes = live_panes()
	local want: { [string]: Seat } = {}
	local heard: { [string]: boolean } = {}
	for _, s in sessions do
		local pane = s.pane
		if s.attached and pane and panes[pane] and not hears_itself(s.harness) then
			for _, p in s.places do
				if p.key and not p.satellite and not p.orchestra then
					want[p.key :: string] = {
						key = p.key :: string, name = p.name, realm = p.realm, karta = p.karta or "?", pane = pane,
					}
					heard[p.key :: string] = p.listening
				end
			end
		end
	end
	seats = want
	for key, w in watchers do
		if off or not want[key] then
			watchers[key] = nil
			stop(w)
		else
			w.seat.pane = want[key].pane
		end
	end
	if off then
		return
	end
	local now = os.time()
	for key, seat in want do
		if not watchers[key] and not heard[key] and (retry_at[key] or 0) <= now then
			spawn(seat)
		end
	end
end

local function read()
	if reading then
		return
	end
	reading = true
	local ok, err = pcall(function()
		tern.process.run({ NODE, HELPER, "agents" }, { timeout_ms = 20000 }, function(r: ProcessResult, _cx: any)
			reading = false
			local decoded, value = pcall(tern.json.decode, r.stdout)
			if decoded and type(value) == "table" and value.ok then
				sync(value.sessions or {})
			else
				local why = if r.timed_out then "нет ответа" elseif r.stderr ~= "" then r.stderr else "код " .. tostring(r.status)
				last_error = "мост: " .. string.sub(if decoded and type(value) == "table" then tostring(value.error) else why, 1, 300)
			end
		end)
	end)
	if not ok then
		reading = false
		last_error = "не запустить " .. NODE .. ": " .. tostring(err)
	end
end

local function tick(_cx: any)
	if not off then
		read()
	end
	tern.timer(READ_MS, tick)
end

-- For the window: what the alarm does here and which kept frames wait for which pane. A frame whose seat is gone
-- still goes to the pane its seat was in, while that pane lives.
local function state(): any
	local panes = live_panes()
	local listening = 0
	for _ in watchers do
		listening += 1
	end
	local n = 0
	for _ in seats do
		n += 1
	end
	local due: { any } = {}
	local at: { [string]: any } = {}
	for _, k in kept do
		local d = at[k.key]
		if not d then
			local seat = seats[k.key]
			local pane = if seat then seat.pane elseif k.pane and panes[k.pane :: number] then k.pane else nil
			d = { key = k.key, name = k.name, pane = pane, cwd = if pane then panes[pane :: number].cwd else nil, n = 0 }
			at[k.key] = d
			table.insert(due, d)
		end
		d.n += 1
	end
	return { off = off, seats = n, listening = listening, kept = #kept, error = last_error, due = due }
end

-- The oldest kept frames of one seat, as many as fit `max` characters (at least one); they leave the store, and the
-- window gives them back when the agent did not take them.
local function take(key: string, max: number): { Kept }
	local items: { Kept } = {}
	local rest: { Kept } = {}
	local size = 0
	local full = false
	for _, k in kept do
		if k.key == key and not full and (#items == 0 or size + #k.text + 2 <= max) then
			table.insert(items, k)
			size += #k.text + 2
		else
			if k.key == key then
				full = true
			end
			table.insert(rest, k)
		end
	end
	if #items > 0 then
		kept = rest
		save("alarm_kept", kept)
	end
	return items
end

local function give_back(frames: any)
	if type(frames) ~= "table" then
		return
	end
	local back: { Kept } = {}
	for _, k in frames do
		if type(k) == "table" and type(k.key) == "string" and type(k.text) == "string" then
			table.insert(back, k)
		end
	end
	for _, k in kept do
		table.insert(back, k)
	end
	kept = back
	save("alarm_kept", kept)
end

local function set_off(value: boolean)
	off = value
	save("alarm_off", if value then true else nil)
	last_error = nil
	table.clear(retry_at)
	table.clear(failures)
	if value then
		sync({})
	else
		read()
	end
end

tern.on("message", function(ev: HostMessage, _cx: EffectCx): any
	local data = ev.data
	if type(data) ~= "table" then
		return nil
	end
	if data.op == "state" then
		return state()
	elseif data.op == "take" and type(data.key) == "string" then
		return { frames = take(data.key, if type(data.max) == "number" then data.max else 16000) }
	elseif data.op == "back" then
		give_back(data.frames)
		return { ok = true }
	elseif data.op == "off" then
		set_off(data.value == true)
		return state()
	end
	return nil
end)

-- A reload is about to replace this VM: what the watchdogs printed is kept, and they end, so the next VM starts its
-- own without two listening to one seat.
tern.on("unload", function(_cx: any)
	for key, w in watchers do
		watchers[key] = nil
		local text = trim(table.concat(w.out, "\n"))
		if text ~= "" then
			keep(w.seat, text)
		end
		if w.child then
			remember((w.child :: Child).pid, nil)
		end
		stop(w)
	end
end)

-- A watchdog a previous VM started ended after that VM was gone: what it printed is kept like any frame.
tern.on("process_exit", function(ev: ProcessExitEvent, _cx: any)
	local pids = load("alarm_pids")
	local seat = if type(pids) == "table" then pids[tostring(ev.pid)] else nil
	if type(seat) ~= "table" then
		return
	end
	remember(ev.pid, nil)
	local text = trim(ev.stdout or "")
	if text ~= "" then
		keep(seat :: Seat, text)
	end
end)

-- Watchdogs left by a VM that is gone without unloading (a crash, Tern quit) still hold their seats' doors; they end
-- here, so the seats are heard again. Only processes running `watchdog-exit` are touched.
local function sweep()
	local pids = load("alarm_pids")
	if type(pids) ~= "table" then
		return
	end
	for spid, _ in pids do
		local pid = tonumber(spid)
		if pid then
			pcall(function()
				tern.process.run({ "ps", "-o", "command=", "-p", spid }, { timeout_ms = 5000 }, function(r: ProcessResult, _cx: any)
					if string.find(r.stdout, "watchdog-exit", 1, true) then
						tern.process.run({ "kill", spid }, { timeout_ms = 5000 }, function(_r: ProcessResult, _c: any) end)
					end
				end)
			end)
			remember(pid :: number, nil)
		end
	end
end

off = load("alarm_off") == true
local saved = load("alarm_kept")
kept = if type(saved) == "table" then saved else {}
-- The window half used to hold the alarm and lease it per window; that lease is no longer read.
save("alarm_lease", nil)
sweep()
tern.timer(0, tick)
