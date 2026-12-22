--!strict
-- The alarm: an Iskron frame for the seat of an agent in a Tern pane wakes that agent once it is idle.
-- Nothing else wakes a sleeping Claude Code, Codex or Antigravity session in Tern: their own watchdogs run inside
-- their turns and are easily left unarmed. Here one `watchdog-exit` per such seat runs as the plugin's child while
-- nobody else listens to the seat; what it prints is kept in tern.kv until the pane's agent is idle and takes it as
-- a prompt (cx.agents:try_ask). Pi/omp and OpenCode hear their frames themselves; seats of the bridge's orchestrator
-- and subagents' seats are left alone, as the BB plugin (iskron-ai/skills, extensions/bb-iskron) leaves them.
-- Nothing here writes to the graph.
local tern = require("tern")

type Place = {
	name: string, realm: string, karta: string?, listening: boolean, satellite: boolean, orchestra: boolean?, key: string?,
}
type Session = { harness: string, attached: boolean, chain: { number }?, places: { Place } }
type Seat = { key: string, name: string, realm: string, karta: string, pane: number }
-- `stopped`: the alarm ended it (seat gone, alarm off), so its end is no failure and is not re-armed.
type Watcher = { seat: Seat, child: Child?, out: { string }, note: string?, stopped: boolean? }
-- A frame printed by a watchdog and not yet taken by the agent; `pane` is where it goes, nil when that pane ended.
type Kept = { key: string, name: string, realm: string, karta: string, pane: number?, text: string, at: number }

export type Summary = { off: boolean, seats: number, listening: number, kept: number, woke: string?, error: string? }

local M = {}

local HOME = tern.getenv("HOME") or ""
local BRIDGE = tern.getenv("ISKRON_BRIDGE_PATH") or ""
if BRIDGE == "" then
	BRIDGE = HOME .. "/.iskron-bridge/iskron-bridge.mjs"
end
-- Seconds before another try after a watchdog ended without a frame (a lost seat, the daemon restarting).
local BACKOFF = { 2, 5, 15, 30 }
-- A frame the watchdog printed re-arms it at once: the bridge marks what comes with nobody listening as stale.
local REARM_MS = 250
-- One prompt carries at most this much; a longer frame goes alone, cut.
local MAX_CHARS = 16000
-- Another window holds the alarm while it renewed its lease this recently (each read of the sessions, 15 s).
local LEASE_S = 45

local node = "node"
local off = false
local watchers: { [string]: Watcher } = {}
local failures: { [string]: number } = {}
local retry_at: { [string]: number } = {}
local seats: { [string]: Seat } = {}
local kept: { Kept } = {}
local woke: string? = nil
local last_error: string? = nil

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

local function blocks(cx: WindowCx): { AgentBlock }
	local ok, list = pcall(function()
		return cx.agents:list()
	end)
	return if ok then list else {}
end

-- The agent pane whose program runs the session's bridge: Tern reports the pane's shell (or `tern acp`) pid, the
-- bridge's chain of parents passes through it.
local function pane_by_chain(list: { AgentBlock }, chain: { number }?): number?
	if not chain then
		return nil
	end
	for _, b in list do
		if b.pid and b.state ~= "exited" then
			for _, p in chain do
				if p == b.pid then
					return b.pane
				end
			end
		end
	end
	return nil
end

function M.pane_for(cx: WindowCx, s: Session): number?
	return pane_by_chain(blocks(cx), s.chain)
end

local function keep(seat: Seat, text: string)
	table.insert(kept, {
		key = seat.key, name = seat.name, realm = seat.realm, karta = seat.karta, pane = seat.pane, text = text, at = os.time(),
	})
	save("alarm_kept", kept)
end

local deliver: (cx: WindowCx) -> ()
local spawn: (seat: Seat) -> ()

local function finished(w: Watcher, status: number, cx: WindowCx?)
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
		tern.timer(REARM_MS, function(_cx: WindowCx?)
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
	if cx then
		deliver(cx)
	end
	tern.chrome.refresh()
end

spawn = function(seat: Seat)
	local w: Watcher = { seat = seat, out = {} }
	watchers[seat.key] = w
	local ok, child = pcall(tern.process.spawn, { node, BRIDGE, "watchdog-exit", seat.key, "--lang", "ru" }, {
		stdout = function(line: string)
			table.insert(w.out, line)
		end,
		stderr = function(line: string)
			if trim(line) ~= "" then
				w.note = trim(line)
			end
		end,
		exit = function(r: SpawnExit, cx: WindowCx?)
			finished(w, r.status, cx)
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

-- The seats of this machine's agents in this window's panes that the alarm wakes, from the bridge's sessions:
-- watchdogs start for the ones nobody listens to and stop for seats that are gone.
function M.sync(cx: WindowCx, sessions: { Session })
	local list = blocks(cx)
	local want: { [string]: Seat } = {}
	local heard: { [string]: boolean } = {}
	for _, s in sessions do
		if s.attached and not hears_itself(s.harness) then
			local pane = pane_by_chain(list, s.chain)
			if pane then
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
	if off or next(want) == nil then
		return
	end
	-- Two windows showing this machine's sessions would each wake the agent; the one holding the lease does. A window
	-- of another host finds none of these panes and takes no lease.
	local me = cx:window_key()
	local lease = load("alarm_lease")
	local now = os.time()
	if type(lease) == "table" and lease.w ~= me and type(lease.at) == "number" and now - lease.at < LEASE_S then
		return
	end
	save("alarm_lease", { w = me, at = now })
	for key, seat in want do
		if not watchers[key] and not heard[key] and (retry_at[key] or 0) <= now then
			spawn(seat)
		end
	end
end

local function header(k: Kept): string
	return "[iskron frame · " .. k.realm .. " · #" .. k.karta .. " · " .. k.name .. "]"
end

local FOOTER = "— Тебя разбудил будильник Искрона в Tern: пока Tern открыт, он сам слушает это место. "
	.. "Сторожа (watchdog, watchdog-exit, Monitor) не запускай: прочти кадры, сделай нужное и кончай ход."

-- Kept frames go to their agents that are idle: one prompt per seat, oldest frames first.
deliver = function(cx: WindowCx)
	if #kept == 0 then
		return
	end
	local list = blocks(cx)
	local by_pane: { [number]: AgentBlock } = {}
	for _, b in list do
		by_pane[b.pane] = b
	end
	local used: { [number]: boolean } = {}
	local done: { [Kept]: boolean } = {}
	local changed = false
	for _, first in kept do
		if done[first] then
			continue
		end
		local pane = first.pane
		if not (pane and by_pane[pane :: number] and by_pane[pane :: number].state ~= "exited") then
			local seat = seats[first.key]
			pane = if seat then seat.pane else nil
		end
		if not pane or used[pane :: number] then
			continue
		end
		local b = by_pane[pane :: number]
		if not b or b.state ~= "idle" then
			continue
		end
		local items: { Kept } = {}
		local texts: { string } = {}
		local size = 0
		for _, k in kept do
			if k.key == first.key and not done[k] then
				local add = #k.text + 2
				if #items > 0 and size + add > MAX_CHARS then
					break
				end
				table.insert(items, k)
				table.insert(texts, if #k.text > MAX_CHARS then string.sub(k.text, 1, MAX_CHARS) .. "\n[обрезано]" else k.text)
				size += add
			end
		end
		local message = header(first) .. "\n\n" .. table.concat(texts, "\n\n") .. "\n\n" .. FOOTER
		local ok, res = pcall(function()
			return cx.agents:try_ask(pane :: number, message)
		end)
		used[pane :: number] = true
		if ok and (res.status == "accepted" or res.status == "queued") then
			for _, k in items do
				done[k] = true
			end
			woke = first.name .. " в " .. (os.date("%H:%M") :: string)
			changed = true
		elseif ok and res.status == "exited" then
			for _, k in items do
				k.pane = nil
			end
			changed = true
		elseif not ok then
			last_error = first.name .. ": " .. tostring(res)
		end
	end
	if next(done) then
		local rest: { Kept } = {}
		for _, k in kept do
			if not done[k] then
				table.insert(rest, k)
			end
		end
		kept = rest
	end
	if changed then
		save("alarm_kept", kept)
		tern.chrome.refresh()
	end
end

function M.deliver(cx: WindowCx)
	if not off then
		deliver(cx)
	end
end

function M.summary(): Summary
	local listening = 0
	for _ in watchers do
		listening += 1
	end
	local n = 0
	for _ in seats do
		n += 1
	end
	return { off = off, seats = n, listening = listening, kept = #kept, woke = woke, error = last_error }
end

function M.set_off(value: boolean, cx: WindowCx, sessions: { Session })
	off = value
	save("alarm_off", if value then true else nil)
	last_error = nil
	table.clear(retry_at)
	table.clear(failures)
	M.sync(cx, sessions)
	if not value then
		deliver(cx)
	end
	tern.chrome.refresh()
end

-- A reload is about to replace this VM: what the watchdogs printed is kept, and they end, so the next VM starts its
-- own without two listening to one seat.
function M.unload()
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
end

-- A watchdog a previous VM started ended after that VM was gone: what it printed is kept like any frame.
function M.process_exit(ev: { pid: number, stdout: string })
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
end

-- Watchdogs left by a window that is gone (Tern quit, a crash) still hold their seats' doors; they end here, so the
-- seats are heard again. Only node processes started in this plugin's folder are touched.
local swept = false
function M.sweep(cx: WindowCx)
	if swept then
		return
	end
	swept = true
	local pids = load("alarm_pids")
	if type(pids) ~= "table" then
		return
	end
	for spid, _ in pids do
		local pid = tonumber(spid)
		if pid then
			cx.procs:find(pid):next(function(info: ProcessInfo?, _err: any)
				if info and string.find(info.name, "node", 1, true) and (info.cwd == nil or info.cwd == tern.plugin.dir) then
					pcall(function()
						cx.procs:signal(pid :: number, "terminate")
					end)
				end
				remember(pid :: number, nil)
			end)
		end
	end
end

function M.init(node_path: string)
	node = node_path
	off = load("alarm_off") == true
	local saved = load("alarm_kept")
	kept = if type(saved) == "table" then saved else {}
end

return M
