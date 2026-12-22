--!strict
-- Iskron panel: a canvas with the bridge's live agents (every harness) and the open cases of every graph.
-- Data comes from iskron.mjs, which reads the machine's iskron-bridge; nothing here writes to the graph.
-- Answering a question opens an agent beside the panel with the human's word; the agent writes, he watches.
local tern = require("tern")
local ui = tern.ui

-- `key`: the place's watchdog key; `orchestra`: a seat the bridge's orchestrator launched and wakes itself.
type Place = {
	name: string, realm: string, karta: string?, primary: boolean, listening: boolean,
	satellite: boolean, last: string?, pending: number?, orchestra: boolean?, key: string?,
}
-- `chain`: the pids above the session's bridge process, which pass through its agent pane's pid.
type Session = {
	id: string, harness: string, cwd: string, attached: boolean, build: string, places: { Place }, chain: { number }?,
}
-- `stale`: nobody leads the case or nobody sits in it, so nothing in it moves.
type Case = { n: number, title: string, state: string, at: string, rest: string?, stale: boolean?, lead: string? }
-- An item addressed to a seat the human holds himself: an invitation into a case, a question, a proposal to close.
-- `orphan`: whoever called is gone and the case has no lead; it stands only because nobody declined it.
type Mine = {
	n: number, kind: string?, what: string?, by: string?, entry: number?, asker_live: boolean?, role: string, key: string?,
	orphan: boolean?,
}
-- A place an agent holds in some graph, on any machine: what iskron.mjs fleet reads from the account's places.
type FleetPlace = {
	realm: string, karta: string, role: string, holder: string, name: string, state: string, listening: boolean,
	harness: string?, model: string?, ago: string?, status: string?, status_at: string?,
}
-- A role the human holds and how many questions stand posed to it in the graph.
type Calling = { karta: number, role: string, n: number }
type Realm = {
	addr: string, rid: string, title: string, changed: string,
	open: { Case }?, abandoned: { Case }?, error: string?, mine: { Mine }?, mine_error: string?, calling: { Calling }?,
	-- Role titles by role number, read with the human's board; agents are named by the role they stand in.
	roles: { [string]: string }?,
}
-- A question card (`ask`) with its options, the asker's recommendation and the answer it got, if any.
type Ask = {
	key: string, form: string?, options: { { id: string, label: string } }, rec: string?, why: string?, to: string?,
	answer: { from: string?, at: string, choice: string?, label: string?, text: string?, accepted: boolean }?,
}
-- One thing said or done in a case, as iskron.mjs parses `history`: names are short, seats dropped.
type Said = {
	i: number, at: string, from: string?, to: string?, event: string?, body: string?,
	record: { key: string, text: string, verdict: string }?,
	ask: Ask?, answer: { reply: number?, choice: string?, label: string?, accepted: boolean }?, ack: { reply: number? }?,
}
type CaseView = {
	title: string?, status: string?, lead: string?, members: { string }, waiting: string?, nodes: { string },
	roles: { [string]: string }, notes: { string }, said: { Said },
}
type Detail = {
	realm: string, n: number, title: string, ledger: string?, said: string?, view: CaseView?, error: string?,
}
-- A line naming one node, as iskron.mjs dresses it: what that node is to this one (`pre`, "часть →"), a mark
-- (○ open, ✓ settled), its title and kind in words, then whom it calls (`to`), its description or the rest.
type NodeRef = {
	n: number, title: string, label: string?, pre: string?, mark: string?, to: string?, desc: string?, extra: string?,
}
-- One line of a node or graph reading: a section head, a sub-head inside it, a node, plain text with #N and №N
-- the panel links, or the node's body as markdown; `d` is the indent under its section.
type Line = { d: number?, sec: boolean?, sub: boolean?, t: string?, note: string?, ref: NodeRef?, md: string? }
-- A node read through one lens (n set), or a graph's overview (n nil); state, modes and how it is manifested lead
-- the node's own reading.
type Page = {
	realm: string, n: number?, lens: string, title: string?, kind: string?, state: string?, modes: string?,
	shown: string?, lines: { Line }?, error: string?,
}
-- A node a question points at: what it is about (vimarsha_of) or what answers it (addressed_by).
type Ref = { n: number, title: string }
-- One question that calls a role, as iskron.mjs questions reads it; `desc` is the start of its text.
type Question = {
	n: number, title: string, genre: string, label: string, desc: string?, about: { Ref }, answers: { Ref },
}
-- Every question that calls one role the human holds in one graph.
type Questions = { realm: string, karta: number, role: string, items: { Question }?, total: number?, error: string? }
-- What the panel shows over its list: a case, a page or a role's questions. Back pops one.
type Screen = { case: Detail?, page: Page?, questions: Questions? }

local TITLE = "Искрон"
local AGENTS_MS = 5000
-- The account's places on every machine; reading them costs no Iskron usage (measured 2026-12-21).
local FLEET_MS = 60000
-- Each cases read is one bridge session and about 30 units of the account's Iskron usage (measured 2026-12-14),
-- so the graph is read rarely; «обновить» reads it at once.
local CASES_MS = 600000
-- With the panel closed, cases are still read this often so the status bar can say what waits for you.
local IDLE_CASES_MS = 1800000
local HELPER = tern.plugin.dir .. "/iskron.mjs"
local HOME = tern.getenv("HOME") or ""

-- Tern's GUI environment may lack the shell PATH, so node is looked up where installers put it.
local NODE = "node"
for _, candidate in { "/opt/homebrew/bin/node", "/usr/local/bin/node", HOME .. "/.local/bin/node", "/usr/bin/node" } do
	if tern.fs.exists(candidate) then
		NODE = candidate
		break
	end
end

local alarm = require("./alarm")
alarm.init(NODE)

local sessions: { Session } = {}
local agents_error: string? = nil
local fleet: { FleetPlace }? = nil
local fleet_error: string? = nil
local realms: { Realm }? = nil
local cases_error: string? = nil
local cases_at: string? = nil
local cases_busy = false
local stack: { Screen } = {}
-- A case reads newest first: what it is at now matters most when you open it.
local newest_first = true
local polling = false

local function canvas_pane(cx: WindowCx): number?
	for _, c in cx.canvas:list() do
		if c.owner == tern.plugin.id and c.title == TITLE then
			return c.pane
		end
	end
	return nil
end

local function clickable(node: Node, key: string, act: string): Node
	local p: { [string]: any } = node.p or {}
	p.key = key
	p.actions = { click = act }
	node.p = p
	return node
end

local function button(label: string, act: string, tone: string): Node
	return clickable(ui.badge(label, tone), "b:" .. act, act)
end

-- A role under the plugin's id, which iskron.css styles by.
local function with_role(node: Node, role: string): Node
	local p: { [string]: any } = node.p or {}
	p.role = role
	node.p = p
	return node
end

-- Folded sections and graph cards, kept in kv so they stay folded across reloads and windows.
-- In a canvas Tern's own `collapsible` head does nothing, and a clickable section swallows the
-- clicks of the rows inside it, so the head's title is a link the plugin's link route claims.
local FOLD = "iskron-panel://fold/"
local folded: { [string]: boolean } = {}
do
	local ok, saved = pcall(tern.kv.get, "folded")
	if ok and type(saved) == "table" then
		for k, v in saved do
			folded[k] = v == true
		end
	end
end

-- A section (or card) whose first head span, the title, folds and unfolds it; counts stay in sight.
-- One shut until opened keeps "open:<id>" in kv instead, so the link route toggles both kinds alike.
local function foldable(id: string, head: { any }, children: { Node }, card: boolean?, shut_at_first: boolean?): Node
	local key = if shut_at_first then "open:" .. id else id
	local shut = if shut_at_first then folded[key] ~= true else folded[key] == true
	local title = head[1] :: Span
	head[1] = ui.link((if shut then "▸ " else "▾ ") .. title.t, FOLD .. key, title.s)
	local body = if shut then {} else children
	return if card then ui.card(head, body) else ui.section(head, body)
end

local NODE_URL = "iskron-panel://node/"
local CASE_URL = "iskron-panel://case/"
local GRAPH_URL = "iskron-panel://graph/"

local function top(): Screen?
	return stack[#stack]
end

-- Text with its node references (#N) and case numbers (№N) as links into the panel, read in `realm`.
local function linked(text: string, realm: string, tone: string?): { any }
	local spans: { any } = {}
	local from, pos = 1, 1
	while true do
		local hs, he, hn = string.find(text, "#(%d+)", pos)
		local cs, ce, cn = string.find(text, "№(%d+)", pos)
		local s: number, e: number, n: string, url: string
		if hs and (not cs or hs < cs) then
			s, e, n, url = hs, he :: number, hn :: string, NODE_URL
		elseif cs then
			s, e, n, url = cs, ce :: number, cn :: string, CASE_URL
		else
			break
		end
		-- "#" glued to a word ("C#1") is no node.
		if url == CASE_URL or s == 1 or not string.match(string.sub(text, s - 1, s - 1), "[%w&/]") then
			if s > from then
				table.insert(spans, ui.span(string.sub(text, from, s - 1), tone))
			end
			table.insert(spans, ui.link(string.sub(text, s, e), url .. realm .. "/" .. n, tone))
			from = e + 1
		end
		pos = e + 1
	end
	if from <= #text then
		table.insert(spans, ui.span(string.sub(text, from), tone))
	end
	return spans
end

-- Markdown with its #N as links to the nodes.
local function md_links(text: string, realm: string): string
	local out = string.gsub(" " .. text, "([^%w&/#%[])#(%d+)", function(pre: string, n: string): string
		return pre .. "[#" .. n .. "](" .. NODE_URL .. realm .. "/" .. n .. ")"
	end)
	return string.sub(out, 2)
end

local function short_path(p: string): string
	if HOME ~= "" and string.sub(p, 1, #HOME) == HOME then
		return "~" .. string.sub(p, #HOME + 1)
	end
	return p
end

-- "2026-12-07T12:40:30.041Z" (UTC) → local "13:40" today, or "07.12" for older days ("07.12 13:40" with_time).
local function when(iso: string?, with_time: boolean?): string
	if not iso then
		return ""
	end
	local y, mo, d, h, mi = string.match(iso, "^(%d+)-(%d+)-(%d+)[T ](%d+):(%d+)")
	if not y then
		return iso
	end
	-- os.time reads a table as local time; the gap between local and UTC readings of now converts it.
	local now = os.time()
	local offset = now - os.time(os.date("!*t", now) :: any)
	local at = os.time({
		year = tonumber(y) :: number, month = tonumber(mo) :: number, day = tonumber(d) :: number,
		hour = tonumber(h) :: number, min = tonumber(mi) :: number, sec = 0,
	}) + offset
	if os.date("%Y-%m-%d", at) == os.date("%Y-%m-%d", now) then
		return os.date("%H:%M", at) :: string
	end
	return os.date(if with_time then "%d.%m %H:%M" else "%d.%m", at) :: string
end

-- Whole days since "2026-12-07 12:40Z" (UTC); nil when it does not parse.
local function days_since(iso: string?): number?
	local y, mo, d = string.match(iso or "", "^(%d+)-(%d+)-(%d+)")
	if not y then
		return nil
	end
	local now = os.date("!*t") :: any
	local today = os.time({ year = now.year, month = now.month, day = now.day, hour = 12 })
	local then_ = os.time({ year = tonumber(y) :: number, month = tonumber(mo) :: number, day = tonumber(d) :: number, hour = 12 })
	return (today - then_) // 86400
end

-- A case without a move for this long reads as idle on the main screen, whoever leads it.
local IDLE_DAYS = 14

-- Words the harness's own command line carries, so a bridge session can be matched to a Tern pane.
local HARNESS_WORDS: { [string]: { string } } = {
	["claude-code"] = { "claude" },
	["omp-coding-agent"] = { "omp" },
	["pi-iskron"] = { "omp" },
	["antigravity-client"] = { "agy", "antigravity", "gemini" },
	["hermes-agent"] = { "hermes" },
	["codex"] = { "codex" },
	["opencode"] = { "opencode" },
}

-- What a person calls the program behind a bridge client name; the bridge reports only the MCP client's name.
local HARNESS_LABEL: { [string]: string } = {
	["claude-code"] = "Claude Code",
	["omp-coding-agent"] = "omp",
	["pi-iskron"] = "omp",
	["antigravity-client"] = "Antigravity",
	["hermes-agent"] = "Hermes",
	["nks-agents"] = "облако Искрона",
	["codex"] = "Codex",
	["opencode"] = "opencode",
}

-- A session's program and where it runs, in a person's words: "omp · omp-optchat", "Hermes · фоновый агент".
-- Hermes runs under its own supervisor from the home directory; a client at "/" is a desktop app, not a project.
local function session_label(s: Session): string
	local label = HARNESS_LABEL[s.harness] or s.harness
	if s.harness == "hermes-agent" then
		return label .. " · фоновый агент"
	elseif s.cwd == "/" then
		return label .. " · приложение"
	elseif s.cwd == HOME or s.cwd == "" then
		return label
	end
	return label .. " · " .. (string.match(s.cwd, "([^/]+)/*$") or s.cwd)
end

local function words_of(harness: string): { string }
	return HARNESS_WORDS[harness] or { (string.match(harness, "^[^-]+") or harness) }
end

local function mentions(text: string?, words: { string }): boolean
	if not text then
		return false
	end
	local lower = string.lower(text)
	for _, w in words do
		if string.find(lower, w, 1, true) then
			return true
		end
	end
	return false
end

-- The Tern pane running this session's harness: an agent block or a terminal in the same directory whose command
-- names the harness. The bridge reports no pane, so two such panes in one directory are told apart only by order;
-- `taken` keeps one pane from being claimed by two sessions in the same render.
local function pane_of(cx: WindowCx, s: Session, taken: { [number]: boolean }): number?
	local exact = alarm.pane_for(cx, s)
	if exact and not taken[exact] then
		return exact
	end
	local words = words_of(s.harness)
	local ok, list = pcall(function()
		return cx.agents:list()
	end)
	if ok then
		for _, a in list do
			if not taken[a.pane] and a.cwd == s.cwd and a.state ~= "exited" and mentions(a.command, words) then
				return a.pane
			end
		end
	end
	for _, p in cx.session:panes() do
		if not taken[p.pane] and p.cwd == s.cwd and (p.kind == "terminal" or p.kind == "agent")
			and (mentions(p.program, words) or mentions(p.title, words)) then
			return p.pane
		end
	end
	return nil
end

-- The pane's own title when it says more than the harness's name (an agent block titles itself by its chat).
local function pane_title(cx: WindowCx, pane: number, harness: string): string?
	for _, p in cx.session:panes() do
		if p.pane == pane then
			local t = string.match(p.title or "", "^%s*(.-)%s*$") or ""
			if t ~= "" and not mentions(t, words_of(harness)) and t ~= short_path(p.cwd or "") then
				return t
			end
			return nil
		end
	end
	return nil
end

-- A bridge place name is "<machine>.<repo>.<model>", with ".root-<hash>" when another agent already stands
-- under that name. The machine is this one, so the panel shows "<repo> · <model>" and a short hash.
local function agent_name(name: string): (string, string?)
	local base, hash = string.match(name, "^(.-)%.root%-(%x+)$")
	local whole = base or name
	local repo, model = string.match(whole, "^[^.]+%.([^.]+)%.(.+)$")
	return if repo and model then repo .. " · " .. model else whole, if hash then string.sub(hash, 1, 6) else nil
end

local function role_title(p: Place): string?
	if not p.karta or not realms then
		return nil
	end
	for _, r in realms do
		if r.addr == p.realm then
			return if r.roles then r.roles[p.karta] else nil
		end
	end
	return nil
end

-- One place as the agent's name: the name and the role it stands in lead; where it stands follows, muted.
local function place_line(p: Place): Node
	local name, hash = agent_name(p.name)
	local spans: { any } = {
		ui.span(if p.listening then "● " else "○ ", if p.listening then "success" else "muted"),
		ui.span(name, "strong"),
	}
	if hash then
		table.insert(spans, ui.span(" ·" .. hash, "muted mono"))
	end
	local role = role_title(p)
	if role then
		table.insert(spans, ui.span("  " .. role, "accent"))
	end
	if p.pending and p.pending > 0 then
		table.insert(spans, ui.span("  ждёт " .. tostring(p.pending), "warning"))
	end
	if p.last then
		table.insert(spans, ui.span("  " .. when(p.last), "muted num"))
	end
	return ui.text(spans)
end

-- One agent's place, on any machine, as a card: name and role, what it said it is doing, then where it runs.
-- `here`: this machine's bridge session holding the place, which may have a Tern pane to jump to.
local function fleet_card(cx: WindowCx, fp: FleetPlace, here: Session?, place: Place?, taken: { [number]: boolean }): Node
	local name, hash = agent_name(fp.name)
	local head: { any } = {
		ui.span(if fp.listening then "● " else "○ ", if fp.listening then "success" else "muted"),
		ui.span(name, "strong"),
	}
	if hash then
		table.insert(head, ui.span(" ·" .. hash, "muted mono"))
	end
	table.insert(head, ui.span("  " .. fp.role, "accent"))
	local body: { Node } = {}
	if fp.status then
		table.insert(body, ui.text({ ui.span(fp.status), ui.span("  " .. when(fp.status_at), "muted num") }))
	end
	local pane = if here then pane_of(cx, here, taken) else nil
	local chips: { Node } = {}
	if pane then
		taken[pane] = true
		table.insert(chips, button("↗ перейти", "jump=" .. tostring(pane), "accent"))
	end
	local where = if fp.harness == "nks-agents" then "облако" elseif here then "здесь" else "не на этой машине"
	table.insert(chips, ui.badge(where, if here then "success" else "muted"))
	if fp.state ~= "живой" then
		table.insert(chips, ui.badge(fp.state, "warning"))
	end
	if place and place.pending and place.pending > 0 then
		table.insert(chips, ui.badge("ждёт " .. tostring(place.pending), "warning"))
	end
	local meta: { string } = { HARNESS_LABEL[fp.harness or ""] or fp.harness or "?" }
	if fp.model then
		table.insert(meta, fp.model)
	end
	table.insert(meta, fp.realm)
	if here then
		table.insert(meta, short_path(here.cwd))
		local title = if pane then pane_title(cx, pane, here.harness) else nil
		if title then
			table.insert(meta, "«" .. title .. "»")
		end
	end
	table.insert(chips, ui.text(ui.span(table.concat(meta, " · "), "muted")))
	table.insert(body, ui.row(chips))
	local card = with_role(ui.card(head, body), "iskron.agent")
	return if pane then clickable(card, "a:" .. fp.holder .. fp.realm, "jump=" .. tostring(pane)) else card
end

local function agents_view(cx: WindowCx): Node
	local rows: { Node } = {}
	if agents_error then
		table.insert(rows, ui.text(ui.span(agents_error, "error")))
	end
	if fleet_error then
		table.insert(rows, ui.text(ui.span(fleet_error, "error")))
	end
	-- This machine's sessions by the names of the places they hold.
	local here: { [string]: { s: Session, p: Place } } = {}
	for _, s in sessions do
		for _, p in s.places do
			here[p.name] = { s = s, p = p }
		end
	end
	local taken: { [number]: boolean } = {}
	local shown: { [string]: boolean } = {}
	local count = 0
	-- Every machine's agents, from the account's places: listening first, then this machine's, then by name.
	-- A cloud agent's loop stands as "<name>.loop" beside it on the same role: one card, not two.
	-- Decoded JSON arrays carry a protected metatable, which table.clone refuses.
	local held: { [string]: boolean } = {}
	for _, fp in fleet or {} do
		held[fp.realm .. "#" .. fp.karta .. " " .. fp.name] = true
	end
	local places: { FleetPlace } = {}
	for _, fp in fleet or {} do
		local base = string.match(fp.name, "^(.+)%.loop$")
		if not (base and held[fp.realm .. "#" .. fp.karta .. " " .. base]) then
			table.insert(places, fp)
		end
	end
	table.sort(places, function(a, b)
		if a.listening ~= b.listening then
			return a.listening
		end
		if (here[a.name] ~= nil) ~= (here[b.name] ~= nil) then
			return here[a.name] ~= nil
		end
		return a.name < b.name
	end)
	for _, fp in places do
		local h = here[fp.name]
		shown[fp.name] = true
		count += 1
		table.insert(rows, fleet_card(cx, fp, if h then h.s else nil, if h then h.p else nil, taken))
	end
	-- This machine's sessions the account's places did not cover: one with a place before the places are read,
	-- and any without a place, which differ only by pid: one line per program and directory, with a count.
	local sorted: { Session } = {}
	for _, s in sessions do
		table.insert(sorted, s)
	end
	table.sort(sorted, function(a, b)
		if a.harness ~= b.harness then
			return a.harness < b.harness
		end
		return a.cwd < b.cwd
	end)
	local placeless: { { s: Session, count: number } } = {}
	for _, s in sorted do
		if #s.places > 0 then
			if not shown[s.places[1].name] then
				count += 1
				local pane = pane_of(cx, s, taken)
				local row: { Node } = {}
				if pane then
					taken[pane] = true
					table.insert(row, button("↗", "jump=" .. tostring(pane), "accent"))
				end
				table.insert(row, place_line(s.places[1]))
				table.insert(rows, ui.row(row))
			end
		else
			local last = placeless[#placeless]
			if last and last.s.harness == s.harness and last.s.cwd == s.cwd then
				last.count += 1
			else
				table.insert(placeless, { s = s, count = 1 })
			end
		end
	end
	if #placeless > 0 then
		table.insert(rows, ui.rule({ ui.span("здесь, но не стоят в графе", "muted") }))
		for _, item in placeless do
			local s = item.s
			local pane = pane_of(cx, s, taken)
			-- No place, so no agent name: the chat title if the pane has one, else the program and folder.
			local title = if pane and item.count == 1 then pane_title(cx, pane, s.harness) else nil
			local label = session_label(s)
			local spans: { any } = if title
				then { ui.span(title), ui.span("  " .. label, "muted") }
				else { ui.span(label, "muted") }
			if item.count > 1 then
				table.insert(spans, ui.span("  ×" .. tostring(item.count), "muted num"))
			end
			if not s.attached then
				table.insert(spans, ui.span("  отцеплена", "warning"))
			end
			local row: { Node } = {}
			if pane then
				taken[pane] = true
				table.insert(row, button("↗", "jump=" .. tostring(pane), "accent"))
			end
			table.insert(row, ui.text(spans))
			table.insert(rows, ui.row(row))
		end
	end
	if count == 0 and #placeless == 0 and not fleet_error then
		table.insert(rows, ui.text(ui.span(if fleet then "Агентов нет." else "Читаю места агентов…", "muted")))
	end
	return foldable("agents", { ui.span("Агенты ", "strong"), ui.span(tostring(count), "muted num") }, rows)
end

local function case_title(realm: string, n: number): string?
	for _, r in realms or {} do
		if r.addr == realm then
			for _, list in { r.open or {}, r.abandoned or {} } do
				for _, c in list do
					if c.n == n then
						return c.title
					end
				end
			end
		end
	end
	return nil
end

-- What waits for the human and can still move: an orphaned invitation is left out.
local function waiting_count(): number
	local total = 0
	for _, r in realms or {} do
		for _, m in r.mine or {} do
			if not m.orphan then
				total += 1
			end
		end
	end
	return total
end

-- What waits for the human, across every graph: questions put to his own seats, then invitations and anything
-- else addressed to them, then how many questions stand posed in the graph to each role he holds.
local function mine_view(): Node
	local head: { any } = { ui.span("Ждёт тебя", "strong") }
	local rows: { Node } = {}
	if not realms then
		table.insert(rows, ui.text(ui.span(if cases_error then "Не прочитано." else "Читаю графы…", "muted")))
		return foldable("mine", head, rows)
	end
	local asks: { Node } = {}
	local invites: { Node } = {}
	local other: { Node } = {}
	local orphans: { Node } = {}
	local roles: { Node } = {}
	local questions = 0
	local gone = false
	local unread: { string } = {}
	for _, r in realms :: { Realm } do
		if r.mine_error then
			table.insert(unread, r.addr)
		end
		for _, m in r.mine or {} do
			local first: { any } = {
				ui.span("№" .. tostring(m.n) .. "  ", "num accent"),
				ui.span(case_title(r.addr, m.n) or "дело"),
				ui.span("  " .. r.addr, "muted"),
			}
			local second: { any } = {
				ui.span((m.what or m.kind or "адресовано") .. (if m.by then " от " .. m.by else "") .. " · на роль " .. m.role, "muted"),
			}
			if m.asker_live == false then
				table.insert(second, ui.span("  звавший ушёл", "warning"))
			end
			local row = clickable(
				ui.col({ ui.text(first), ui.text(second) }),
				"m:" .. r.addr .. ":" .. tostring(m.n) .. ":" .. (m.key or tostring(m.entry)),
				"case=" .. r.addr .. " " .. tostring(m.n)
			)
			local key = m.key or ""
			if m.orphan then
				table.insert(orphans, row)
			elseif m.what == "вопрос" or string.sub(key, 1, 4) == "ask:" then
				table.insert(asks, row)
			elseif m.what == "приглашение" or string.sub(key, 1, 7) == "invite:" then
				table.insert(invites, row)
				gone = gone or m.asker_live == false
			else
				table.insert(other, row)
			end
		end
		for _, q in r.calling or {} do
			questions += q.n
			table.insert(roles, clickable(
				ui.text({
					ui.span(q.role),
					ui.span("  " .. r.addr, "muted"),
					ui.span("  вопросов: " .. tostring(q.n), "warning num"),
				}),
				"q:" .. r.addr .. ":" .. tostring(q.karta),
				"questions=" .. r.addr .. " " .. tostring(q.karta)
			))
		end
	end
	local function group(title: string, list: { Node }, note: string?)
		if #list == 0 then
			return
		end
		table.insert(rows, ui.text(ui.span(title .. " · " .. tostring(#list), "muted strong")))
		if note then
			table.insert(rows, ui.text(ui.span(note, "muted")))
		end
		for _, row in list do
			table.insert(rows, row)
		end
	end
	group("Вопросы тебе", asks)
	group("Приглашения в дела", invites, if gone
		then "Приглашение стоит, пока ты не войдёшь; снять его может только звавший."
		else nil)
	group("Прочее", other)
	local total = #asks + #invites + #other
	table.insert(head, ui.span("  " .. tostring(total), if total > 0 then "warning num" else "muted num"))
	if total == 0 then
		table.insert(rows, ui.text(ui.span("Ничего не ждёт.", "muted")))
	end
	-- Out of the count, shut until opened: what nobody can move but you, and the graph's standing questions.
	if #orphans > 0 then
		local n = #orphans
		table.insert(orphans, 1, ui.text(ui.span(
			"Звавший агент ушёл, в деле никого и нет ведущего; дело открыто только из-за этого приглашения. "
				.. "Граф даёт снять его только тебе самому, со своего места.",
			"muted"
		)))
		table.insert(rows, foldable("orphans", {
			ui.span("Брошенные приглашения", "muted"),
			ui.span("  " .. tostring(n), "muted num"),
		}, orphans, nil, true))
	end
	if #roles > 0 then
		table.insert(rows, foldable("questions", {
			ui.span("Открытые вопросы на твои роли", "muted"),
			ui.span("  " .. tostring(questions), "muted num"),
		}, roles, nil, true))
	end
	if #unread > 0 then
		table.insert(rows, ui.text(ui.span("Не проверены: " .. table.concat(unread, ", "), "muted")))
	end
	return foldable("mine", head, rows)
end

local function case_line(r: Realm, c: Case, abandoned: boolean): Node
	local spans: { any } = {
		ui.span("№" .. tostring(c.n) .. "  ", "num accent"),
		ui.span(c.title),
		ui.span("  " .. when(c.at), "muted num"),
	}
	if abandoned and c.rest then
		table.insert(spans, ui.span("  остаток: " .. c.rest, "muted"))
	end
	return clickable(ui.text(spans), "c:" .. r.addr .. ":" .. tostring(c.n), "case=" .. r.addr .. " " .. tostring(c.n))
end

local function cases_view(): Node
	local children: { Node } = {}
	local head: { any } = { ui.span("Дела", "strong") }
	if cases_busy then
		table.insert(head, ui.span("  обновляю…", "muted"))
	elseif cases_at then
		table.insert(head, ui.span("  " .. cases_at, "muted num"))
	end
	if cases_error then
		table.insert(children, ui.text(ui.span(cases_error, "error")))
	end
	if not realms then
		if not cases_error then
			table.insert(children, ui.text(ui.span("Читаю графы…", "muted")))
		end
		return foldable("cases", head, children)
	end
	-- A graph gets a card only for cases that move: someone leads them or sits in them, and they moved lately.
	-- The rest and the abandoned ones (closed, a remainder left) go to one section shut until opened; graphs with
	-- nothing moving go to one line.
	local quiet: { string } = {}
	local unread: { string } = {}
	local idle: { Node } = {}
	local idle_n = 0
	for _, r in realms :: { Realm } do
		local live: { Node } = {}
		local still: { Node } = {}
		for _, c in r.open or {} do
			local quiet_long = (days_since(c.at) or 0) > IDLE_DAYS
			table.insert(if c.stale or quiet_long then still else live, case_line(r, c, false))
		end
		for _, c in r.abandoned or {} do
			table.insert(still, case_line(r, c, true))
		end
		if r.error then
			table.insert(unread, r.addr)
		elseif #live == 0 then
			table.insert(quiet, r.addr)
		else
			table.insert(children, foldable("realm:" .. r.addr, {
				ui.span(r.addr, "strong"),
				ui.span("  " .. r.title, "muted"),
				ui.span("  в работе " .. tostring(#live), "accent"),
				ui.span("  "),
				ui.link("обзор", GRAPH_URL .. r.addr, "muted"),
			}, live, true))
		end
		if #still > 0 then
			idle_n += #still
			table.insert(idle, ui.text({ ui.link(r.addr, GRAPH_URL .. r.addr, "strong"), ui.span("  " .. r.title, "muted") }))
			for _, row in still do
				table.insert(idle, row)
			end
		end
	end
	if #children == 0 and not cases_error then
		table.insert(children, ui.text(ui.span("Ни одно дело сейчас не движется.", "muted")))
	end
	if idle_n > 0 then
		table.insert(idle, 1, ui.text(ui.span(
			"В деле никого, ушёл ведущий или больше двух недель без движения; брошенные закрыты, но в них остался "
				.. "неразобранный остаток.",
			"muted"
		)))
		table.insert(children, foldable("idle", {
			ui.span("Без движения", "muted"),
			ui.span("  " .. tostring(idle_n), "muted num"),
		}, idle, nil, true))
	end
	if #quiet > 0 then
		local spans: { any } = { ui.span("Тихо: ", "muted") }
		for k, addr in quiet do
			if k > 1 then
				table.insert(spans, ui.span(", ", "muted"))
			end
			table.insert(spans, ui.link(addr, GRAPH_URL .. addr, "muted"))
		end
		table.insert(children, ui.text(spans))
	end
	if #unread > 0 then
		table.insert(children, ui.text(ui.span("Не прочитаны (нет доступа или ошибка): " .. table.concat(unread, ", "), "muted")))
	end
	return foldable("cases", head, children)
end

-- Multi-line tool text, one text node per line so line breaks survive.
local function text_block(text: string): Node
	local lines: { Node } = {}
	for line in string.gmatch(text .. "\n", "([^\n]*)\n") do
		table.insert(lines, ui.text(line))
	end
	return ui.lines(lines)
end

local VERDICT_TONE: { [string]: string } = { ok = "success", partial = "warning", bad = "warning" }

local function person(v: CaseView, name: string): { Span }
	local spans = { ui.span(name, "strong") }
	local role = v.roles[name]
	if role then
		table.insert(spans, ui.span("  " .. role, "muted"))
	end
	return spans
end

-- The case's title, then where it stands: state, who leads, who else is in, who is awaited, its nodes.
local function case_head(d: Detail, v: CaseView): Node
	local items: { { Spans } } = {}
	if v.status then
		table.insert(items, { "состояние", ui.span(v.status, if v.status == "открыто" then "accent" else "muted") })
	end
	if v.lead then
		table.insert(items, { "ведёт", person(v, v.lead) })
	end
	local first = true
	for _, m in v.members do
		if m ~= v.lead then
			table.insert(items, { if first then "в деле" else "", person(v, m) })
			first = false
		end
	end
	if v.waiting then
		table.insert(items, { "ждут", ui.span(v.waiting, "warning") })
	end
	if #v.nodes > 0 then
		table.insert(items, { "узлы", linked(table.concat(v.nodes, ", "), d.realm) })
	end
	local children: { Node } = { ui.kv(items) }
	local notes: { Node } = {}
	for _, line in v.notes do
		table.insert(notes, ui.text(ui.span(line, "muted")))
	end
	if #notes > 0 then
		table.insert(children, ui.lines(notes))
	end
	local head: { Span } = { ui.span("№" .. tostring(d.n) .. "  ", "accent"), ui.span(v.title or d.title, "strong") }
	table.insert(head, ui.span("  " .. d.realm, "muted"))
	return ui.card(head, children)
end

-- A question card as the one asked sees it in Telegram: the question, its options with the asker's recommendation,
-- and what was answered. The panel cannot answer: the graph takes an answer only from a seat of the asked role, and
-- the panel's bridge session holds none of the human's (from_standing_unknown).
local ISKRON_WINDOW = "https://app.iskron.ru/"
local function ask_card(d: Detail, e: Said, a: Ask, stamp: string): Node
	local head: { Span } = { ui.span(stamp, "muted"), ui.span(e.from or "платформа", "strong") }
	table.insert(head, ui.span(" спрашивает" .. (if a.to then " " .. (a.to :: string) else ""), "muted"))
	local children: { Node } = {}
	if e.body then
		table.insert(children, ui.md(md_links(e.body :: string, d.realm)))
	end
	local ans = a.answer
	local rows: { Item } = {}
	for _, o in a.options do
		local chosen = ans ~= nil and ans.choice == o.id
		local detail: { Span } = {}
		if a.rec == o.id then
			table.insert(detail, ui.span("★ советует " .. (e.from or "спросивший"), "accent"))
		end
		if chosen then
			table.insert(detail, ui.span("  выбрано", "success"))
		end
		table.insert(rows, {
			label = ui.span((if chosen then "● " else "○ ") .. o.label, if chosen then "strong" else nil),
			detail = detail,
			tone = if chosen then "success" else nil,
		})
	end
	if #rows > 0 then
		table.insert(children, ui.list(rows))
	end
	if a.why then
		table.insert(children, ui.text(ui.span("Почему советует: " .. (a.why :: string), "muted")))
	end
	if ans then
		local said: { any } = { ui.span("Ответ", "strong") }
		if ans.label and #rows == 0 then
			table.insert(said, ui.span("  " .. (ans.label :: string)))
		end
		table.insert(said, ui.span("  " .. (ans.from or "") .. " · " .. when(ans.at, true), "muted"))
		table.insert(said, if ans.accepted
			then ui.span("  · принят", "success")
			else ui.span("  · ждёт, пока спросивший примет", "warning"))
		table.insert(children, ui.text(said))
		if ans.text then
			table.insert(children, ui.md(md_links(ans.text :: string, d.realm)))
		end
	else
		table.insert(children, ui.text({
			ui.span("Ждёт ответа. ", "warning"),
			ui.span("Ответ граф принимает только с места спрошенной роли, поэтому отсюда не ответить: в Telegram или в ", "muted"),
			ui.link("окне Искрона", ISKRON_WINDOW),
			ui.span(" — вариантом или своими словами.", "muted"),
		}))
	end
	return with_role(ui.card(head, children), "iskron.ask")
end

-- What was said, as a conversation: each message a card with its text as markdown; entries, invitations and
-- other bare events between messages stay one quiet line each. A question card shows its round in one place, so
-- the answer and its acceptance stay quiet lines.
local function said_view(d: Detail, v: CaseView): { Node }
	local items: { Node } = {}
	local quiet: { Node } = {}
	local function flush()
		if #quiet > 0 then
			table.insert(items, ui.lines(quiet))
			quiet = {}
		end
	end
	local n = #v.said
	for k = 1, n do
		local e = v.said[if newest_first then n + 1 - k else k]
		local stamp = when(e.at, true) .. "  "
		if e.ask then
			flush()
			table.insert(items, ask_card(d, e, e.ask :: Ask, stamp))
		elseif e.ack and e.body then
			flush()
			table.insert(items, ui.card(
				{ ui.span(stamp, "muted"), ui.span(e.from or "платформа", "strong"), ui.span("  · принял ответ", "muted") },
				{ ui.md(md_links(e.body :: string, d.realm)) }
			))
		elseif e.answer or e.ack then
			local who = if e.from then (e.from :: string) .. " · " else ""
			local what = if e.answer
				then "ответил" .. (if e.answer.label then ": " .. (e.answer.label :: string) else " своими словами")
				else "принял ответ"
			table.insert(quiet, ui.text(ui.span(stamp .. who .. what, "muted")))
		elseif e.body or e.record then
			flush()
			local head: { Span } = { ui.span(stamp, "muted"), ui.span(e.from or "платформа", "strong") }
			if e.to then
				table.insert(head, ui.span(" → " .. e.to, "muted"))
			end
			local text = e.body
			if e.record then
				local r = e.record :: { key: string, text: string, verdict: string }
				table.insert(head, ui.span("  · было «" .. r.key .. "» = " .. r.verdict, VERDICT_TONE[r.verdict] or "muted"))
				text = r.text
			elseif e.event then
				table.insert(head, ui.span("  · " .. (e.event :: string), "muted"))
			end
			table.insert(items, ui.card(head, { ui.md(md_links(text or "", d.realm)) }))
		else
			local who = if e.from then (e.from :: string) .. " · " else ""
			table.insert(quiet, ui.text(ui.span(stamp .. who .. (e.event or ""), "muted")))
		end
	end
	flush()
	return items
end

local function detail_view(d: Detail): Node
	if d.error then
		return ui.text(ui.span(d.error, "warning"))
	elseif not d.ledger then
		return ui.text(ui.span("Читаю дело…", "muted"))
	end
	local v = d.view
	-- A history the parser could not split is shown as the bridge printed it.
	if not v or (#v.said == 0 and (d.said or "") ~= "") then
		return ui.col({
			ui.card(ui.span("Где дело стоит", "strong"), { text_block(d.ledger :: string) }),
			ui.card(ui.span("Сказанное", "strong"), { text_block(d.said or "") }),
		})
	end
	local cv = v :: CaseView
	local children: { Node } = { case_head(d, cv) }
	local order = if newest_first then "новое сверху" else "по порядку"
	table.insert(children, ui.rule({ ui.span("Сказанное · " .. tostring(#cv.said) .. " · " .. order, "muted") }))
	for _, node in said_view(d, cv) do
		table.insert(children, node)
	end
	return ui.col(children)
end

local LENSES: { { string } } = {
	{ "card", "карточка" }, { "around", "окрестность" }, { "back", "← истоки" }, { "forward", "эстафета →" },
	{ "questions", "вопросы" }, { "bianhua", "превращения" }, { "net", "сеть" },
}
local INDENT = "\u{A0}\u{A0}\u{A0}"

-- What a node's state asks of anyone: still sought or guarded wants attention, settled is done.
local function state_tone(state: string): string
	if string.find(state, "ищем") or string.find(state, "стереж") then
		return "warning"
	elseif string.find(state, "разреш") or string.find(state, "отпущ") then
		return "success"
	end
	return "accent"
end

-- A node named in a reading: its title as a link with its number quiet beside it, what it is to this node in
-- front, its kind and whom it calls after; its description under it in smaller type.
local function ref_lines(r: NodeRef, realm: string, d: number): { Node }
	local pad = if d > 0 then ui.span(string.rep(INDENT, d)) else nil
	local spans: { any } = {}
	if pad then
		table.insert(spans, pad)
	end
	if r.mark then
		table.insert(spans, ui.span((r.mark :: string) .. " ", if r.mark == "✓" then "success" else "muted"))
	end
	if r.pre then
		table.insert(spans, ui.span((r.pre :: string) .. "  ", "muted"))
	end
	table.insert(spans, ui.link(r.title, NODE_URL .. realm .. "/" .. tostring(r.n)))
	table.insert(spans, ui.span(" #" .. tostring(r.n), "muted num"))
	if r.label then
		table.insert(spans, ui.span("  · " .. (r.label :: string), "muted"))
	end
	if r.to then
		table.insert(spans, ui.span("  → ", "muted"))
		for _, s in linked(r.to :: string, realm, "muted") do
			table.insert(spans, s)
		end
	end
	if r.extra then
		table.insert(spans, ui.span("  ", "muted"))
		for _, s in linked(r.extra :: string, realm, "muted") do
			table.insert(spans, s)
		end
	end
	local out = { ui.text(spans) }
	if r.desc then
		local desc = linked(r.desc :: string, realm, "muted")
		if pad then
			table.insert(desc, 1, ui.span(string.rep(INDENT, d)))
		end
		table.insert(out, with_role(ui.text(desc), "iskron.desc"))
	end
	return out
end

-- A section's lines: nodes and text in runs, each sub-head opening a new run, the body as markdown.
local function section_body(lines: { Line }, realm: string): { Node }
	local body: { Node } = {}
	local run: { Node } = {}
	local function flush()
		if #run > 0 then
			table.insert(body, ui.lines(run))
			run = {}
		end
	end
	for _, l in lines do
		local d = l.d or 0
		if l.md then
			flush()
			table.insert(body, ui.md(l.md :: string))
		elseif l.sub then
			flush()
			local spans: { any } = {}
			if d > 0 then
				table.insert(spans, ui.span(string.rep(INDENT, d)))
			end
			table.insert(spans, ui.span(l.t or "", "strong"))
			if l.note then
				table.insert(spans, ui.span("  " .. (l.note :: string), "muted num"))
			end
			table.insert(run, ui.text(spans))
		elseif l.ref then
			for _, node in ref_lines(l.ref :: NodeRef, realm, d) do
				table.insert(run, node)
			end
		elseif (l.t or "") == "" then
			flush()
		else
			local t = l.t :: string
			-- "+4 ниже верхнего уровня", "… ещё 11 этого типа", "(нет — шаги не смоделированы)": remarks, not content.
			local quiet = string.match(t, "^[+…(]") ~= nil
			local spans = linked(t, realm, if quiet then "muted" else nil)
			if d > 0 then
				table.insert(spans, 1, ui.span(string.rep(INDENT, d)))
			end
			table.insert(run, ui.text(spans))
		end
	end
	flush()
	return body
end

-- A node through one lens, or a graph's overview: a head card with the node's kind and state as chips and the
-- lenses as tabs, then each section of the reading as its own card. On the card lens the node's own text leads.
local function page_view(p: Page): Node
	local head: { any } = {}
	if p.n then
		table.insert(head, ui.span("#" .. tostring(p.n) .. "  ", "accent num"))
	end
	table.insert(head, ui.span(p.title or (if p.n then "узел" else "граф"), "strong"))
	local chips: { Node } = {}
	if p.kind then
		table.insert(chips, ui.badge(p.kind :: string, "accent"))
	end
	if p.state then
		table.insert(chips, ui.badge(p.state :: string, state_tone(p.state :: string)))
	end
	if p.shown then
		table.insert(chips, ui.badge(p.shown :: string, "muted"))
	end
	table.insert(chips, ui.text(ui.span(p.realm, "muted")))
	local children: { Node } = { ui.row(chips) }
	if p.modes then
		table.insert(children, with_role(ui.text(ui.span("модусы: " .. (p.modes :: string), "muted")), "iskron.desc"))
	end
	if p.n then
		local tabs: { Node } = {}
		for _, l in LENSES do
			table.insert(tabs, button(l[2], "lens=" .. l[1], if l[1] == p.lens then "accent" else "muted"))
		end
		table.insert(children, with_role(ui.row(tabs), "iskron.tabs"))
	end
	local out: { Node } = { ui.card(head, children) }
	if p.error then
		table.insert(out, ui.text(ui.span(p.error :: string, "warning")))
		return ui.col(out)
	elseif not p.lines then
		table.insert(out, ui.text(ui.span("Читаю…", "muted")))
		return ui.col(out)
	end
	local lines = p.lines :: { Line }
	if #lines == 0 then
		table.insert(out, ui.text(ui.span("Эта линза здесь ничего не показывает.", "muted")))
		return ui.col(out)
	end
	-- Lines before the first section stand bare; each section becomes a card.
	local cards: { Node } = {}
	local lead: Node? = nil
	local sec: Line? = nil
	local under: { Line } = {}
	local function close()
		if sec then
			local s = sec :: Line
			local shead: { any } = { ui.span(s.t or "", "strong") }
			if s.note then
				table.insert(shead, ui.span("  " .. (s.note :: string), "muted num"))
			end
			local card = ui.card(shead, section_body(under, p.realm))
			local has_md = false
			for _, l in under do
				has_md = has_md or l.md ~= nil
			end
			if has_md and p.lens == "card" and not lead then
				lead = card
			else
				table.insert(cards, card)
			end
		else
			for _, node in section_body(under, p.realm) do
				table.insert(out, node)
			end
		end
		under = {}
	end
	for _, l in lines do
		if l.sec then
			close()
			sec = l
		else
			table.insert(under, l)
		end
	end
	close()
	if lead then
		table.insert(out, lead :: Node)
	end
	for _, card in cards do
		table.insert(out, card)
	end
	return ui.col(out)
end

-- Doubts and the other disputes want the human's choice; risks want accepting, lowering or releasing; hints, a nod.
local QUESTION_GROUPS: { { string } } = {
	{ "choice", "Ждут твоего решения", "" },
	{ "risk", "Риски", "Принять как есть, снизить работой или отпустить, если уже не грозит." },
	{ "hint", "Подсказки", "Принять к сведению или отпустить." },
}

local function refs(label: string, list: { Ref }, realm: string, tone: string): Node
	local spans: { any } = { ui.span(label, tone) }
	for i, r in list do
		if i > 1 then
			table.insert(spans, ui.span(" · ", "muted"))
		end
		table.insert(spans, ui.link(r.title, NODE_URL .. realm .. "/" .. tostring(r.n)))
	end
	return ui.text(spans)
end

local function question_card(qs: Questions, q: Question): Node
	local url = NODE_URL .. qs.realm .. "/" .. tostring(q.n)
	local head: { any } = { ui.link("#" .. tostring(q.n), url, "accent num"), ui.span("  "), ui.link(q.title, url, "strong") }
	local body: { Node } = {}
	if q.desc then
		table.insert(body, ui.text(linked(q.desc :: string, qs.realm, "muted")))
	end
	if #q.about > 0 then
		table.insert(body, refs("о чём: ", q.about, qs.realm, "muted"))
	end
	if #q.answers > 0 then
		table.insert(body, refs("ответ в графе: ", q.answers, qs.realm, "success"))
	end
	local id = qs.realm .. " " .. tostring(qs.karta) .. " " .. tostring(q.n)
	table.insert(body, ui.row({
		button("ответить…", "qanswer=" .. id, "accent"),
		button("разобрать с агентом", "qdiscuss=" .. id, "muted"),
		button("снять…", "qdrop=" .. id, "muted"),
		ui.badge(q.label, "muted"),
	}))
	return ui.card(head, body)
end

-- A role's questions, grouped by what they want of the human; those the graph already shows an answer to come first,
-- since they likely only need closing. Each has its buttons: the panel itself still writes nothing.
local function questions_view(qs: Questions): Node
	local head: { any } = { ui.span(qs.role, "strong"), ui.span("  " .. qs.realm, "muted") }
	if qs.total then
		table.insert(head, ui.span("  " .. tostring(qs.total), "warning num"))
	end
	local out: { Node } = { ui.card(head, {
		ui.text(ui.span(
			"Вопросы, которые граф ставит этой роли и которые ещё зовут. «ответить…» — напиши ответ своими словами, "
				.. "рядом откроется агент и запишет его в граф. «разобрать с агентом» — агент объяснит вопрос и предложит "
				.. "варианты, ничего не записывая. «снять…» — вопрос не нужен или поставлен некорректно.",
			"muted"
		)),
	}) }
	if qs.error then
		table.insert(out, ui.text(ui.span(qs.error :: string, "warning")))
		return ui.col(out)
	elseif not qs.items then
		table.insert(out, ui.text(ui.span("Читаю…", "muted")))
		return ui.col(out)
	end
	local items = qs.items :: { Question }
	if #items == 0 then
		table.insert(out, ui.text(ui.span("Ни один вопрос эту роль не зовёт.", "muted")))
		return ui.col(out)
	end
	local answered: { Node } = {}
	local groups: { [string]: { Node } } = { choice = {}, risk = {}, hint = {} }
	for _, q in items do
		local card = question_card(qs, q)
		if #q.answers > 0 then
			table.insert(answered, card)
		else
			table.insert(groups[if q.genre == "risk" or q.genre == "hint" then q.genre else "choice"], card)
		end
	end
	local base = "q:" .. qs.realm .. "#" .. tostring(qs.karta) .. ":"
	if #answered > 0 then
		table.insert(answered, 1, ui.text(ui.span(
			"К ним в графе уже есть ответ, а вопрос не закрыт: сверь и закрой, скорее всего хватит «ответить…» словом «да, отвечено».",
			"muted"
		)))
		table.insert(out, foldable(base .. "answered", {
			ui.span("Похоже, уже отвечены", "strong"),
			ui.span("  " .. tostring(#answered - 1), "muted num"),
		}, answered))
	end
	for _, g in QUESTION_GROUPS do
		local list = groups[g[1]]
		if #list > 0 then
			local n = #list
			if g[3] ~= "" then
				table.insert(list, 1, ui.text(ui.span(g[3], "muted")))
			end
			table.insert(out, foldable(base .. g[1], { ui.span(g[2], "strong"), ui.span("  " .. tostring(n), "muted num") }, list))
		end
	end
	if qs.total and (qs.total :: number) > #items then
		table.insert(out, ui.text(ui.span("Прочитано " .. tostring(#items) .. " из " .. tostring(qs.total), "muted")))
	end
	return ui.col(out)
end

local function screen(cx: WindowCx): Node
	local here = top()
	if here and here.case then
		return detail_view(here.case :: Detail)
	elseif here and here.page then
		return page_view(here.page :: Page)
	elseif here and here.questions then
		return questions_view(here.questions :: Questions)
	end
	return ui.col({ mine_view(), agents_view(cx), cases_view() })
end

local function view(cx: WindowCx): Node
	return with_role(screen(cx), "iskron.view")
end

-- The bottom bar stays in sight however far the view is scrolled; it keeps only what you press, so it stays one line:
-- where to go on the left, what to do with this screen on the right.
local function dock(): Node
	local here = top()
	local go: { Node } = {}
	local act: { Node } = {}
	if not here then
		table.insert(go, button("граф…", "graphs", "muted"))
		table.insert(go, button("найти…", "search", "muted"))
		table.insert(act, button("↻ обновить", "refresh", "muted"))
	else
		table.insert(go, button("← назад", "back", "accent"))
		if #stack > 1 then
			table.insert(go, button("⌂", "home", "muted"))
		end
		table.insert(go, button("найти…", "search", "muted"))
		if here.case then
			table.insert(act, button(if newest_first then "↑ новое сверху" else "↓ по порядку", "order", "muted"))
		end
		table.insert(act, button("↻ обновить", "reload", "muted"))
	end
	return with_role(ui.col({
		with_role(ui.row({ with_role(ui.row(go), "iskron.dock.go"), with_role(ui.row(act), "iskron.dock.act") }), "iskron.dock.bar"),
	}), "iskron.dock")
end

local function redraw(cx: WindowCx)
	local pane = canvas_pane(cx)
	if pane then
		cx.canvas:set(pane, { view = view(cx), dock = dock() })
	end
end

local function run_helper(args: { string }, timeout_ms: number, done: (any, string?, WindowCx?) -> ())
	local argv = { NODE, HELPER }
	for _, a in args do
		table.insert(argv, a)
	end
	local ok, err = pcall(function()
		tern.process.run(argv, { timeout_ms = timeout_ms }, function(r, cx)
			if r.timed_out then
				done(nil, "нет ответа за " .. tostring(timeout_ms // 1000) .. " с", cx)
				return
			end
			local decoded_ok, value = pcall(tern.json.decode, r.stdout)
			if not decoded_ok or type(value) ~= "table" then
				local why = if r.stderr ~= "" then r.stderr else "код " .. tostring(r.status)
				done(nil, "iskron.mjs: " .. string.sub(why, 1, 300), cx)
			elseif not value.ok then
				done(nil, tostring(value.error), cx)
			else
				done(value, nil, cx)
			end
		end)
	end)
	if not ok then
		done(nil, "не запустить " .. NODE .. ": " .. tostring(err), nil)
	end
end

local function load_agents()
	run_helper({ "agents" }, 20000, function(value, err, cx)
		if value then
			sessions = value.sessions or {}
			agents_error = nil
			if cx then
				alarm.sync(cx, sessions)
			end
		else
			agents_error = "Мост: " .. tostring(err)
		end
		if cx then
			redraw(cx)
		end
		tern.chrome.refresh()
	end)
end

local function load_fleet()
	run_helper({ "fleet" }, 30000, function(value, err, cx)
		if value then
			fleet = value.places or {}
			fleet_error = nil
		else
			fleet_error = "Места агентов не прочитаны: " .. tostring(err)
		end
		if cx then
			redraw(cx)
		end
		tern.chrome.refresh()
	end)
end

local function load_cases()
	if cases_busy then
		return
	end
	cases_busy = true
	run_helper({ "cases" }, 120000, function(value, err, cx)
		cases_busy = false
		if value then
			realms = value.realms or {}
			cases_error = nil
			cases_at = os.date("%H:%M") :: string
		else
			cases_error = "Дела не прочитаны: " .. tostring(err)
		end
		if cx then
			redraw(cx)
		end
		tern.chrome.refresh()
	end)
end

-- `keep`: the case already shown, left in sight while it is read again in its place.
local function open_case(realm: string, n: number, keep: Detail?)
	local d: Detail = {
		realm = realm, n = n, title = if keep then keep.title else case_title(realm, n) or "",
		ledger = keep and keep.ledger, said = keep and keep.said, view = keep and keep.view,
	}
	local screen: Screen = { case = d }
	if keep then
		stack[#stack] = screen
	else
		table.insert(stack, screen)
	end
	run_helper({ "read", realm, "№" .. tostring(n) }, 60000, function(value, err, cx)
		if value then
			d.ledger = value.ledger
			d.said = value.said
			d.view = value.view
			d.error = nil
		else
			d.error = tostring(err)
		end
		if cx and top() == screen then
			redraw(cx)
		end
	end)
end

-- A node through `lens` (n nil: the graph's overview). `keep`: the page shown, replaced in place; its title stays,
-- and its lines too while the same lens is read again.
local function open_page(realm: string, n: number?, lens: string, keep: Page?)
	local p: Page = {
		realm = realm, n = n, lens = lens, title = keep and keep.title, kind = keep and keep.kind,
		state = keep and keep.state, modes = keep and keep.modes, shown = keep and keep.shown,
		lines = if keep and keep.lens == lens then keep.lines else nil,
	}
	local screen: Screen = { page = p }
	if keep then
		stack[#stack] = screen
	else
		table.insert(stack, screen)
	end
	local args = if n then { "node", realm, tostring(n), lens } else { "graph", realm }
	run_helper(args, 60000, function(value, err, cx)
		if value then
			p.lines = value.lines or {}
			p.title = value.title or p.title
			p.kind = value.kind or p.kind
			p.state = value.state or p.state
			p.modes = value.modes or p.modes
			p.shown = value.shown or p.shown
			p.error = nil
		else
			p.error = tostring(err)
		end
		if cx and top() == screen then
			redraw(cx)
		end
	end)
end

-- The questions that call role `karta` in `realm`. `keep`: the list shown, replaced in place while it is read again.
local function open_questions(realm: string, karta: number, keep: Questions?)
	local role = "роль #" .. tostring(karta)
	for _, r in realms or {} do
		if r.addr == realm then
			for _, c in r.calling or {} do
				if c.karta == karta then
					role = c.role
				end
			end
		end
	end
	local qs: Questions = { realm = realm, karta = karta, role = role, items = keep and keep.items, total = keep and keep.total }
	local screen: Screen = { questions = qs }
	if keep then
		stack[#stack] = screen
	else
		table.insert(stack, screen)
	end
	run_helper({ "questions", realm, tostring(karta) }, 60000, function(value, err, cx)
		if value then
			qs.items = value.items or {}
			qs.total = value.total
			qs.error = nil
		else
			qs.error = "Вопросы не прочитаны: " .. tostring(err)
		end
		if cx and top() == screen then
			redraw(cx)
		end
	end)
end

-- An agent beside the panel, started on `prompt`, in the folder of a local agent that stands in `realm`
-- (its project, its AGENTS.md), else in home. The agent is the one the user's agent settings name.
local function start_agent(cx: WindowCx, realm: string, prompt: string)
	local cwd = "~"
	for _, s in sessions do
		for _, p in s.places do
			if p.realm == realm and cwd == "~" then
				cwd = s.cwd
			end
		end
	end
	local ok, err = pcall(function()
		cx.agents:start({ prompt = prompt, cwd = cwd, how = "split" })
	end)
	if ok then
		cx:toast("info", "Агент открыт рядом", "Когда он запишет, нажми «обновить»")
	else
		cx:toast("error", "Агент не открылся", tostring(err))
	end
end

-- The buttons of a question: what the human says, handed to an agent with where the question stands.
local function on_question(cx: WindowCx, act: string, value: string)
	local realm, karta, n = string.match(value, "^(%S+) (%d+) (%d+)$")
	local here = top()
	local qs = here and here.questions
	if not realm or not qs then
		return
	end
	local q: Question? = nil
	for _, it in (qs :: Questions).items or {} do
		if it.n == tonumber(n) then
			q = it
		end
	end
	if not q then
		return
	end
	local what = "вопрос #" .. (n :: string) .. " «" .. (q :: Question).title .. "» в графе " .. (realm :: string)
		.. " (поставлен моей роли «" .. (qs :: Questions).role .. "», #" .. (karta :: string) .. ")"
	if act == "qdiscuss" then
		start_agent(cx, realm, "Помоги мне ответить на " .. what .. ". Открой его и то, о чём он (iskron_look), "
			.. "коротко объясни, в чём вопрос и что уже сделано, и предложи 2–3 варианта ответа с рекомендацией. "
			.. "Ничего в граф не пиши, пока я не выберу.")
		return
	end
	local answer = act == "qanswer"
	cx:prompt({
		placeholder = if answer then "Твой ответ на #" .. n else "Почему снимаешь #" .. n .. " (например: вопрос поставлен некорректно)",
		action = if answer then "ответить" else "снять",
	}):next(function(text, _err, pcx)
		if not text or text == "" or not pcx then
			return
		end
		if answer then
			start_agent(pcx, realm :: string, "Мой ответ на " .. what .. ": «" .. (text :: string) .. "».\n\n"
				.. "Открой вопрос (iskron_look), запиши мой ответ в граф по скиллу inquiry и закрой вопрос, если ответ его "
				.. "закрывает; если не закрывает, скажи, чего не хватает. В конце одной строкой: что записал.")
		else
			start_agent(pcx, realm :: string, "Снимаю " .. what .. ". Причина: «" .. (text :: string) .. "».\n\n"
				.. "Отпусти его по скиллу inquiry (visarjana с этой причиной) и одной строкой скажи, что записал.")
		end
	end)
end

local function realm_items(): { PickItem }
	local items: { PickItem } = {}
	for _, r in realms or {} do
		table.insert(items, { label = r.addr, detail = r.title, realm = r.addr })
	end
	return items
end

-- A graph's overview, the graph picked from all you can read.
local function pick_graph(cx: WindowCx)
	local items = realm_items()
	if #items == 0 then
		cx:toast("info", "Графы ещё не прочитаны")
		return
	end
	cx:pick({ items = items, placeholder = "Обзор графа", action = "открыть" }):next(function(item, _err, pcx)
		if item and pcx then
			open_page(item.realm :: string, nil, "overview")
			redraw(pcx)
		end
	end)
end

-- Full-text search for a node, in the graph on screen or one picked; the found nodes come as a picker.
local function search(cx: WindowCx)
	local function ask(realm: string, acx: WindowCx)
		acx:prompt({ placeholder = "Найти узел в " .. realm, action = "найти" }):next(function(q, _err, qcx)
			if not q or q == "" or not qcx then
				return
			end
			run_helper({ "search", realm, q :: string }, 60000, function(value, err, scx)
				if not scx then
					return
				end
				if not value then
					scx:toast("error", "Поиск не прошёл", tostring(err))
					return
				end
				local items: { PickItem } = {}
				for _, it in value.items or {} do
					table.insert(items, { label = it.name, detail = "#" .. tostring(it.n) .. " · " .. it.kind, n = it.n })
				end
				if #items == 0 then
					scx:toast("info", "Ничего не нашлось", q)
					return
				end
				local found = if value.total > #items
					then tostring(#items) .. " из " .. tostring(value.total)
					else tostring(#items)
				scx:pick({ items = items, placeholder = "«" .. q .. "»: " .. found, action = "открыть" }):next(function(item, _e, icx)
					if item and icx then
						open_page(realm, item.n :: number, "card")
						redraw(icx)
					end
				end)
			end)
		end)
	end
	local here = top()
	local realm = here
		and (
			(here.page and (here.page :: Page).realm)
			or (here.case and (here.case :: Detail).realm)
			or (here.questions and (here.questions :: Questions).realm)
		)
	if realm then
		ask(realm, cx)
		return
	end
	local items = realm_items()
	if #items == 0 then
		cx:toast("info", "Графы ещё не прочитаны")
		return
	end
	cx:pick({ items = items, placeholder = "В каком графе искать", action = "выбрать" }):next(function(item, _err, pcx)
		if item and pcx then
			ask(item.realm :: string, pcx)
		end
	end)
end

-- This machine's agents every 5 s, every machine's every minute, cases every 10 min, only while the canvas is open.
local function poll(cx: WindowCx)
	if polling then
		return
	end
	polling = true
	local since_cases = 0
	local since_fleet = 0
	load_agents()
	load_fleet()
	load_cases()
	local function tick(tcx: WindowCx?)
		if not tcx or not canvas_pane(tcx) then
			polling = false
			return
		end
		since_cases += AGENTS_MS
		since_fleet += AGENTS_MS
		load_agents()
		if since_fleet >= FLEET_MS then
			since_fleet = 0
			load_fleet()
		end
		if since_cases >= CASES_MS then
			since_cases = 0
			load_cases()
		end
		tern.timer(AGENTS_MS, tick)
	end
	tern.timer(AGENTS_MS, tick)
end

-- Opens the panel beside, or focuses it when it is open already; false when it would not open.
local function open_panel(cx: WindowCx): boolean
	local pane = canvas_pane(cx)
	if pane then
		cx.layout:focus(pane)
	else
		local opened, err = cx.canvas:open({
			title = TITLE,
			about = "Что ждёт тебя, твои агенты на всех машинах и дела, которые движутся. Сама панель в граф "
				.. "не пишет: клик по агенту переводит в его вкладку, клик по делу показывает его журнал, "
				.. "ответ на вопрос уходит агенту, которого панель откроет рядом.",
			view = view(cx),
			dock = dock(),
			how = "beside",
			focus = false,
		})
		if not opened then
			cx:toast("error", "Панель Искрона не открылась", err)
			return false
		end
	end
	poll(cx)
	return true
end

tern.command({
	id = "open",
	title = "Iskron: панель",
	icon = "user",
	run = function(cx)
		open_panel(cx)
	end,
})
-- ⌘⇧I is Tern's inbox; three modifiers keep clear of the app's own chords, as the SDK examples do.
tern.bind(if tern.runtime.os == "macos" then "cmd+alt+shift+i" else "ctrl+alt+shift+i", "plugin.iskron.open")

-- Links the panel draws: fold heads, nodes (#N), cases (№N) and graph overviews.
tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	local url = link.url
	local id = string.match(url, "^iskron%-panel://fold/(.+)$")
	if id then
		folded[id] = if folded[id] then nil else true
		pcall(tern.kv.set, "folded", folded)
		redraw(cx)
		return { handled = true }
	end
	local realm, n = string.match(url, "^iskron%-panel://node/(.+)/(%d+)$")
	if realm and n then
		open_page(realm, tonumber(n), "card")
		redraw(cx)
		return { handled = true }
	end
	realm, n = string.match(url, "^iskron%-panel://case/(.+)/(%d+)$")
	if realm and n then
		open_case(realm, tonumber(n) :: number)
		redraw(cx)
		return { handled = true }
	end
	realm = string.match(url, "^iskron%-panel://graph/(.+)$")
	if realm then
		open_page(realm, nil, "overview")
		redraw(cx)
		return { handled = true }
	end
	return nil
end)

tern.on("canvas_action", function(ev: CanvasAction, cx: WindowCx): boolean?
	if ev.owner ~= tern.plugin.id then
		return false
	end
	local act, value = ev.act, ev.value
	if not value then
		local a, v = string.match(act, "^([^=]+)=(.*)$")
		if a then
			act, value = a, v
		end
	end
	if act == "jump" and value then
		local pane = tonumber(value)
		local ok = pane and pcall(function()
			cx.layout:focus(pane :: number)
		end)
		if not ok then
			cx:toast("error", "Вкладка агента не найдена")
		end
	elseif act == "case" and value then
		local realm, n = string.match(value, "^(%S+) (%d+)$")
		if realm and n then
			open_case(realm, tonumber(n) :: number)
			redraw(cx)
		end
	elseif act == "node" and value then
		local realm, n, lens = string.match(value, "^(%S+) (%d+) (%a+)$")
		if realm and n and lens then
			open_page(realm, tonumber(n), lens)
			redraw(cx)
		end
	elseif act == "lens" and value then
		local here = top()
		if here and here.page then
			local p = here.page :: Page
			open_page(p.realm, p.n, value, p)
			redraw(cx)
		end
	elseif act == "questions" and value then
		local realm, karta = string.match(value, "^(%S+) (%d+)$")
		if realm and karta then
			open_questions(realm, tonumber(karta) :: number)
			redraw(cx)
		end
	elseif (act == "qanswer" or act == "qdiscuss" or act == "qdrop") and value then
		on_question(cx, act, value)
	elseif act == "order" then
		newest_first = not newest_first
		redraw(cx)
	elseif act == "reload" then
		local here = top()
		if here and here.case then
			local d = here.case :: Detail
			open_case(d.realm, d.n, d)
		elseif here and here.page then
			local p = here.page :: Page
			open_page(p.realm, p.n, p.lens, p)
		elseif here and here.questions then
			local qs = here.questions :: Questions
			open_questions(qs.realm, qs.karta, qs)
		end
		redraw(cx)
	elseif act == "back" then
		table.remove(stack)
		redraw(cx)
	elseif act == "home" then
		table.clear(stack)
		redraw(cx)
	elseif act == "graphs" then
		pick_graph(cx)
	elseif act == "search" then
		search(cx)
	elseif act == "refresh" and polling then
		load_agents()
		load_fleet()
		load_cases()
		redraw(cx)
	end
	-- Starts polling when a reload or restart left the canvas without it; a no-op otherwise.
	poll(cx)
	return true
end)

-- A canvas survives plugin reloads and restarts; resume polling for it, at window start and right after a reload.
-- Without the panel, cases are read every few minutes for the status bar.
local background = false
local function background_tick(_cx: WindowCx?)
	if not polling then
		load_cases()
	end
	tern.timer(IDLE_CASES_MS, background_tick)
end
-- The widget's card names the agents too; reading them costs no Iskron usage, so they stay fresh without the panel.
local function background_agents(_cx: WindowCx?)
	if not polling then
		load_agents()
		load_fleet()
	end
	tern.timer(FLEET_MS, background_agents)
end
-- The alarm hands kept frames to idle agents every 5 s and reads the sessions every 15 s; with the panel open they
-- are read every 5 s anyway.
local ALARM_MS = 5000
local ALARM_READ_MS = 15000
local alarm_since = 0
local function alarm_tick(cx: WindowCx?)
	if cx then
		alarm.deliver(cx)
	end
	alarm_since += ALARM_MS
	if alarm_since >= ALARM_READ_MS then
		alarm_since = 0
		if not polling and not alarm.summary().off then
			load_agents()
		end
	end
	tern.timer(ALARM_MS, alarm_tick)
end
local function start(cx: WindowCx?)
	if cx then
		alarm.sweep(cx)
	end
	if cx and canvas_pane(cx) then
		poll(cx)
	end
	if not background then
		background = true
		if not polling then
			load_cases()
			load_agents()
			load_fleet()
		end
		tern.timer(IDLE_CASES_MS, background_tick)
		tern.timer(FLEET_MS, background_agents)
		tern.timer(ALARM_MS, alarm_tick)
	end
end
tern.on("window_start", start)
tern.timer(0, start)
tern.on("unload", function(_cx: WindowCx?)
	alarm.unload()
end)
tern.on("process_exit", function(ev: any, _cx: WindowCx?)
	alarm.process_exit(ev)
end)

tern.command({
	id = "alarm",
	title = "Iskron: будильник вкл/выкл",
	icon = "user",
	run = function(cx)
		local off = not alarm.summary().off
		alarm.set_off(off, cx, sessions)
		cx:toast("info", if off then "Будильник Искрона выключен" else "Будильник Искрона включён",
			if off then "Агентов в Tern кадры больше не будят" else "Кадр месту агента в Tern будит его, когда он свободен")
	end,
})

-- The widget bar's Iskron widget: what waits for you; resting the pointer on it shows a card with what waits,
-- the agents and the cases that move, each a button; a click opens the panel.
local CARD_ROWS = 6
-- The card is about 400 px wide: a row's label, text and button stay on one line within these many characters;
-- a row without a button has room for more.
local CARD_TEXT = 24
local CARD_WIDE = 34

-- At most `n` characters, cut on a character boundary; a card row takes 200 at most.
local function clip(s: string, n: number): string
	if (utf8.len(s) or 0) <= n then
		return s
	end
	return string.sub(s, 1, (utf8.offset(s, n) or #s + 1) - 1) .. "…"
end

local function graph_short(addr: string): string
	return string.match(addr, "/(.+)$") or addr
end

-- The places of every machine's agents, as the panel's «Агенты» lists them: a cloud agent's loop folded into it,
-- listening first, then this machine's.
local function widget_agents(): { { name: string, role: string?, realm: string, live: boolean, session: Session? } }
	local here: { [string]: Session } = {}
	for _, s in sessions do
		for _, p in s.places do
			here[p.name] = s
		end
	end
	local out = {}
	if fleet then
		local held: { [string]: boolean } = {}
		for _, fp in fleet :: { FleetPlace } do
			held[fp.realm .. "#" .. fp.karta .. " " .. fp.name] = true
		end
		for _, fp in fleet :: { FleetPlace } do
			local base = string.match(fp.name, "^(.+)%.loop$")
			if not (base and held[fp.realm .. "#" .. fp.karta .. " " .. base]) then
				table.insert(out, { name = fp.name, role = fp.role, realm = fp.realm, live = fp.listening, session = here[fp.name] })
			end
		end
	else
		for _, s in sessions do
			for _, p in s.places do
				table.insert(out, { name = p.name, role = role_title(p), realm = p.realm, live = p.listening, session = s })
			end
		end
	end
	table.sort(out, function(a, b)
		if a.live ~= b.live then
			return a.live
		end
		if (a.session ~= nil) ~= (b.session ~= nil) then
			return a.session ~= nil
		end
		return a.name < b.name
	end)
	return out
end

local function widget_card(): { any }
	local rows: { any } = {}
	local waiting = waiting_count()
	table.insert(rows, { heading = true, text = "Ждёт тебя", label = if realms then tostring(waiting) else nil })
	if not realms then
		table.insert(rows, { text = clip(cases_error or "Читаю графы…", 200), tone = if cases_error then "error" else "muted" })
	elseif waiting == 0 then
		table.insert(rows, { text = "Ничего не ждёт", tone = "muted" })
	else
		local shown = 0
		for _, r in realms :: { Realm } do
			for _, m in r.mine or {} do
				if not m.orphan and shown < CARD_ROWS then
					shown += 1
					local title = case_title(r.addr, m.n) or m.what or "дело"
					table.insert(rows, {
						id = "case " .. r.addr .. " " .. tostring(m.n),
						label = "№" .. tostring(m.n),
						text = clip(title, CARD_TEXT),
						tone = "warn",
						actions = { { id = "open", label = "открыть" } },
					})
				end
			end
		end
		if waiting > shown then
			table.insert(rows, { text = "ещё " .. tostring(waiting - shown) .. " — в панели", tone = "muted" })
		end
	end

	local agents = widget_agents()
	local live = 0
	for _, a in agents do
		if a.live then
			live += 1
		end
	end
	table.insert(rows, { heading = true, text = "Агенты", label = if #agents > 0 then tostring(live) .. " из " .. tostring(#agents) else nil })
	if #agents == 0 then
		table.insert(rows, { text = if fleet or #sessions > 0 then "Агентов нет" else "Читаю места агентов…", tone = "muted" })
	end
	for i, a in agents do
		if i > CARD_ROWS then
			table.insert(rows, { text = "ещё " .. tostring(#agents - CARD_ROWS) .. " — в панели", tone = "muted" })
			break
		end
		local name, hash = agent_name(a.name)
		local row: { [string]: any } = {
			label = (if a.live then "● " else "○ ") .. (if hash then name .. " ·" .. hash else name),
			text = if a.session then clip(a.role or "", CARD_TEXT) else clip((a.role or "") .. " · " .. graph_short(a.realm), CARD_WIDE),
			tone = if a.live then nil else "muted",
		}
		if a.session then
			row.id = "agent " .. (a.session :: Session).id
			row.actions = { { id = "go", label = "перейти" } }
		end
		table.insert(rows, row)
	end

	local a = alarm.summary()
	local alarm_text = if a.off then "выключен"
		elseif a.kept > 0 then "ждут кадры: " .. tostring(a.kept)
		elseif a.seats == 0 then "мест в Tern нет"
		elseif a.woke then "будил " .. a.woke
		else "слушает " .. tostring(a.listening) .. " из " .. tostring(a.seats)
	table.insert(rows, {
		id = "alarm",
		label = "Будильник",
		text = clip(alarm_text, CARD_TEXT),
		tone = if a.kept > 0 then "warn" else "muted",
		actions = { { id = "toggle", label = if a.off then "вкл" else "выкл" } },
	})

	local moving: { { realm: string, c: Case } } = {}
	for _, r in realms or {} do
		for _, c in r.open or {} do
			local days = days_since(c.at)
			if not c.stale and (days == nil or days <= IDLE_DAYS) then
				table.insert(moving, { realm = r.addr, c = c })
			end
		end
	end
	table.sort(moving, function(a, b)
		return a.c.at > b.c.at
	end)
	if #moving > 0 then
		table.insert(rows, { heading = true, text = "Дела", label = tostring(#moving) })
		for i, item in moving do
			if i > CARD_ROWS then
				break
			end
			table.insert(rows, {
				id = "case " .. item.realm .. " " .. tostring(item.c.n),
				label = "№" .. tostring(item.c.n),
				text = clip(item.c.title, CARD_TEXT),
				actions = { { id = "open", label = "открыть" } },
			})
		end
	end

	table.insert(rows, {
		id = "panel",
		text = if cases_busy then "обновляю…" elseif cases_at then "графы прочитаны в " .. cases_at else TITLE,
		tone = "muted",
		actions = { { id = "panel", label = "панель" }, { id = "refresh", label = "обновить" } },
	})
	return rows
end

tern.chrome.widget("iskron", {
	name = "Искрон",
	description = "Что ждёт тебя, агенты на всех машинах и дела, которые движутся",
	icon = "user",
	render = function(_pane)
		local n = waiting_count()
		return {
			text = if n > 0 then "ждёт тебя " .. tostring(n) else TITLE,
			tone = if n > 0 then "warn" else nil,
			command = "plugin.iskron.open",
			card = widget_card(),
		}
	end,
})

tern.on("widget_action", function(ev: any, cx: WindowCx): boolean?
	if ev.widget ~= "iskron" then
		return false
	end
	local row: string = ev.row or ""
	if row == "alarm" then
		alarm.set_off(not alarm.summary().off, cx, sessions)
		return true
	end
	if row == "panel" and ev.act == "refresh" then
		load_agents()
		load_fleet()
		load_cases()
		tern.chrome.refresh()
		return true
	end
	local sid = string.match(row, "^agent (.+)$")
	if sid then
		for _, s in sessions do
			if s.id == sid then
				local pane = pane_of(cx, s, {})
				if pane and pcall(function()
					cx.layout:focus(pane :: number)
				end) then
					return true
				end
			end
		end
		cx:toast("info", "Вкладка агента не найдена", "Агент стоит в графе, но его панель в Tern не нашлась")
		return true
	end
	if not open_panel(cx) then
		return true
	end
	local realm, n = string.match(row, "^case (%S+) (%d+)$")
	if realm and n then
		table.clear(stack)
		open_case(realm, tonumber(n) :: number)
		redraw(cx)
	end
	return true
end)
