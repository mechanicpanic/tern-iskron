--!strict
-- The alarm's window half: the frames the host halves (host.luau) keep for agents in Tern panes go to those agents
-- as prompts once they are idle (cx.agents:try_ask), on every machine this window is attached to where the plugin
-- is installed: this one and remote hosts. A host hands each frame out once, so two windows never deliver it twice;
-- one the agent did not take goes back. Nothing here writes to the graph.
local tern = require("tern")

-- Kept frames of one seat on a host, and the pane (the host's own id) and folder of its agent.
type Due = { key: string, name: string, pane: number?, cwd: string?, n: number }
type HostState = { off: boolean, seats: number, listening: number, kept: number, error: string?, due: { Due } }
type Frame = { key: string, name: string, realm: string, karta: string, text: string }
-- `missing`: the host's plugin did not answer (not installed there, turned off, an older Tern).
type Host = { name: string, state: HostState?, missing: string?, asking: boolean, next_at: number, busy: { [string]: boolean } }

export type Summary = {
	off: boolean, seats: number, listening: number, kept: number, woke: string?, error: string?, missing: { string },
}

local M = {}

-- One prompt carries at most this much; a longer frame goes alone, cut.
local MAX_CHARS = 16000
local ASK_MS = 10000
-- A host whose plugin did not answer is asked again this much later.
local QUIET_S = 60

local hosts: { [number]: Host } = {}
local woke: string? = nil
local last_error: string? = nil

local function send(cx: WindowCx, host: number, data: any): Awaitable<any>?
	local ok, aw = pcall(function()
		return cx.hosts:send(host, data, { timeout_ms = ASK_MS })
	end)
	if not ok then
		last_error = tostring(aw)
		return nil
	end
	return aw
end

local function blocks(cx: WindowCx): { AgentBlock }
	local ok, list = pcall(function()
		return cx.agents:list()
	end)
	return if ok then list else {}
end

local function host_by_id(cx: WindowCx, id: number): ManagedHost?
	local ok, list = pcall(function()
		return cx.hosts:list()
	end)
	if ok then
		for _, h in list do
			if h.id == id then
				return h
			end
		end
	end
	return nil
end

-- The agent block of a seat's pane in this window. This machine's pane ids are the window's. A remote pane's id in
-- the window packs the host's tag with it, and Tern says not to compute with it; so the pane is that host's agent in
-- the seat's folder, told apart by the AGENT_NAME its command sets when there are several.
local function agent_for(h: ManagedHost, d: Due, list: { AgentBlock }): (AgentBlock?, string?)
	if not d.pane then
		return nil, nil
	end
	if h.kind == "local" then
		for _, b in list do
			if b.pane == d.pane then
				return b, nil
			end
		end
		return nil, nil
	end
	local mine: { [number]: boolean } = {}
	for _, p in h.panes do
		mine[p] = true
	end
	local found: { AgentBlock } = {}
	for _, b in list do
		if mine[b.pane] and b.state ~= "exited" and b.cwd == d.cwd then
			table.insert(found, b)
		end
	end
	if #found <= 1 then
		return found[1], nil
	end
	local named: { AgentBlock } = {}
	for _, b in found do
		local c = b.command or ""
		local at = "AGENT_NAME=" .. d.name
		if string.find(c .. " ", at .. " ", 1, true) or string.find(c, at .. "'", 1, true) then
			table.insert(named, b)
		end
	end
	if #named == 1 then
		return named[1], nil
	end
	return nil, "в " .. tostring(d.cwd) .. " на " .. h.name .. " несколько агентов, не различить"
end

local function header(f: Frame): string
	return "[iskron frame · " .. f.realm .. " · #" .. f.karta .. " · " .. f.name .. "]"
end

local FOOTER = "— Тебя разбудил будильник Искрона в Tern: он сам слушает это место. "
	.. "Сторожа (watchdog, watchdog-exit, Monitor) не запускай: прочти кадры, сделай нужное и кончай ход."

local function prompt(frames: { Frame }): string
	local texts: { string } = {}
	for _, f in frames do
		table.insert(texts, if #f.text > MAX_CHARS then string.sub(f.text, 1, MAX_CHARS) .. "\n[обрезано]" else f.text)
	end
	return header(frames[1]) .. "\n\n" .. table.concat(texts, "\n\n") .. "\n\n" .. FOOTER
end

-- Kept frames of a host go to their agents that are idle in this window: one prompt per seat, oldest frames first.
local function deliver(cx: WindowCx, h: ManagedHost, e: Host)
	local st = e.state
	if not st or st.off or #st.due == 0 then
		return
	end
	local list = blocks(cx)
	for _, d in st.due do
		if e.busy[d.key] then
			continue
		end
		local b, why = agent_for(h, d, list)
		if why then
			last_error = d.name .. ": " .. why
		end
		if not b or b.state ~= "idle" then
			continue
		end
		local pane = b.pane
		local aw = send(cx, h.id, { op = "take", key = d.key, max = MAX_CHARS })
		if not aw then
			continue
		end
		e.busy[d.key] = true
		aw:next(function(answer: any, err: any, tcx: WindowCx?)
			local frames = if type(answer) == "table" and type(answer.frames) == "table" then answer.frames else {}
			if err or #frames == 0 then
				e.busy[d.key] = nil
				if err then
					last_error = h.name .. ": " .. tostring(err)
				end
				return
			end
			local ok, res = false, nil :: any
			if tcx then
				ok, res = pcall(function()
					return (tcx :: WindowCx).agents:try_ask(pane, prompt(frames))
				end)
			end
			if ok and (res.status == "accepted" or res.status == "queued") then
				e.busy[d.key] = nil
				woke = d.name .. " в " .. (os.date("%H:%M") :: string)
				tern.chrome.refresh()
				return
			end
			if not ok and res ~= nil then
				last_error = d.name .. ": " .. tostring(res)
			end
			local back = if tcx then send(tcx :: WindowCx, h.id, { op = "back", frames = frames }) else nil
			if back then
				back:next(function(_a: any, _e: any, _c: WindowCx?)
					e.busy[d.key] = nil
				end)
			else
				e.busy[d.key] = nil
			end
		end)
	end
end

-- Asks every attached host's half what it keeps and hands what waits to idle agents.
function M.poll(cx: WindowCx)
	local ok, list = pcall(function()
		return cx.hosts:list()
	end)
	if not ok then
		return
	end
	local now = os.time()
	local seen: { [number]: boolean } = {}
	for _, h in list do
		seen[h.id] = true
		local e = hosts[h.id]
		if not e or e.name ~= h.name then
			e = { name = h.name, asking = false, next_at = 0, busy = {} }
			hosts[h.id] = e
		end
		local entry = e :: Host
		if h.state ~= "connected" then
			entry.state = nil
			entry.missing = nil
			continue
		end
		if entry.asking or now < entry.next_at then
			continue
		end
		local aw = send(cx, h.id, { op = "state" })
		if not aw then
			continue
		end
		entry.asking = true
		local id = h.id
		aw:next(function(answer: any, err: any, scx: WindowCx?)
			entry.asking = false
			if err or type(answer) ~= "table" then
				entry.state = nil
				entry.missing = tostring(err)
				entry.next_at = os.time() + QUIET_S
			else
				entry.state = answer
				entry.missing = nil
				local host = if scx then host_by_id(scx :: WindowCx, id) else nil
				if scx and host then
					deliver(scx :: WindowCx, host :: ManagedHost, entry)
				end
			end
			tern.chrome.refresh()
		end)
	end
	for id in hosts do
		if not seen[id] then
			hosts[id] = nil
		end
	end
end

function M.summary(): Summary
	local s: Summary = { off = false, seats = 0, listening = 0, kept = 0, woke = woke, error = last_error, missing = {} }
	local answered, all_off = false, true
	for _, e in hosts do
		local st = e.state
		if st then
			answered = true
			all_off = all_off and st.off
			s.seats += st.seats
			s.listening += st.listening
			s.kept += st.kept
			if st.error and not s.error then
				s.error = e.name .. ": " .. st.error
			end
		elseif e.missing then
			table.insert(s.missing, e.name)
		end
	end
	s.off = answered and all_off
	return s
end

-- Turns the alarm off or on on every attached host that runs the plugin.
function M.set_off(value: boolean, cx: WindowCx)
	last_error = nil
	for id, e in hosts do
		if e.state then
			(e.state :: HostState).off = value
			local aw = send(cx, id, { op = "off", value = value })
			if aw then
				aw:next(function(answer: any, err: any, _c: WindowCx?)
					if not err and type(answer) == "table" then
						e.state = answer
					end
					tern.chrome.refresh()
				end)
			end
		end
	end
	tern.chrome.refresh()
end

return M
