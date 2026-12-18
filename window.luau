--!strict
-- Iskron panel: a canvas with the bridge's live agents (every harness) and the open cases of every graph.
-- Data comes from iskron.mjs, which reads the machine's iskron-bridge; nothing here writes to the graph.
local tern = require("tern")
local ui = tern.ui

type Place = {
	name: string, realm: string, karta: string?, primary: boolean, listening: boolean,
	satellite: boolean, last: string?, pending: number?,
}
type Session = { id: string, harness: string, cwd: string, attached: boolean, build: string, places: { Place } }
type Case = { n: number, title: string, state: string, at: string, rest: string? }
-- An item addressed to a seat the human holds himself: an invitation into a case, a question, a proposal to close.
type Mine = {
	n: number, kind: string?, what: string?, by: string?, entry: number?, asker_live: boolean?, role: string, key: string?,
}
-- A role the human holds and how many questions stand posed to it in the graph.
type Calling = { karta: number, role: string, n: number }
type Realm = {
	addr: string, rid: string, title: string, changed: string,
	open: { Case }?, abandoned: { Case }?, error: string?, mine: { Mine }?, mine_error: string?, calling: { Calling }?,
	-- Role titles by role number, read with the human's board; agents are named by the role they stand in.
	roles: { [string]: string }?,
}
-- One thing said or done in a case, as iskron.mjs parses `history`: names are short, seats dropped.
type Said = {
	i: number, at: string, from: string?, to: string?, event: string?, body: string?,
	record: { key: string, text: string, verdict: string }?,
}
type CaseView = {
	title: string?, status: string?, lead: string?, members: { string }, waiting: string?, nodes: { string },
	roles: { [string]: string }, notes: { string }, said: { Said },
}
type Detail = {
	realm: string, n: number, title: string, ledger: string?, said: string?, view: CaseView?, error: string?,
}
-- One line of a node or graph reading as iskron.mjs shapes it: indent level, a section head, plain text with
-- #N and №N the panel links, or the node's body as markdown.
type Line = { d: number?, h: boolean?, t: string?, md: string? }
-- A node read through one lens (n set), or a graph's overview (n nil).
type Page = {
	realm: string, n: number?, lens: string, title: string?, kind: string?, lines: { Line }?, error: string?,
}
-- What the panel shows over its list: a case or a page. Back pops one.
type Screen = { case: Detail?, page: Page? }

local TITLE = "Искрон"
local AGENTS_MS = 5000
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

local sessions: { Session } = {}
local agents_error: string? = nil
local realms: { Realm }? = nil
local cases_error: string? = nil
local cases_at: string? = nil
local cases_busy = false
local stack: { Screen } = {}
local show_abandoned: { [string]: boolean } = {}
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
local function foldable(id: string, head: { any }, children: { Node }, card: boolean?): Node
	local shut = folded[id] == true
	local title = head[1] :: Span
	head[1] = ui.link((if shut then "▸ " else "▾ ") .. title.t, FOLD .. id, title.s)
	local body = if shut then {} else children
	return if card then ui.card(head, body) else ui.section(head, body)
end

local NODE_URL = "iskron-panel://node/"
local CASE_URL = "iskron-panel://case/"
local GRAPH_URL = "iskron-panel://graph/"
local LENS_URL = "iskron-panel://lens/"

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

-- Words the harness's own command line carries, so a bridge session can be matched to a Tern pane.
local HARNESS_WORDS: { [string]: { string } } = {
	["claude-code"] = { "claude" },
	["omp-coding-agent"] = { "omp" },
	["antigravity-client"] = { "agy", "antigravity", "gemini" },
	["hermes-agent"] = { "hermes" },
	["codex"] = { "codex" },
	["opencode"] = { "opencode" },
}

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

local function agents_view(cx: WindowCx): Node
	local rows: { Node } = {}
	if agents_error then
		table.insert(rows, ui.text(ui.span(agents_error, "error")))
	end
	-- Sessions with a place first, then by harness and directory.
	-- Decoded JSON arrays carry a protected metatable, which table.clone refuses.
	local sorted: { Session } = {}
	for _, s in sessions do
		table.insert(sorted, s)
	end
	table.sort(sorted, function(a, b)
		if (#a.places > 0) ~= (#b.places > 0) then
			return #a.places > 0
		end
		if a.harness ~= b.harness then
			return a.harness < b.harness
		end
		return a.cwd < b.cwd
	end)
	-- Sessions without a place differ only by pid: one row per harness and directory, with a count.
	local shown: { { s: Session, count: number } } = {}
	for _, s in sorted do
		local last = shown[#shown]
		if last and #s.places == 0 and #last.s.places == 0 and last.s.harness == s.harness
			and last.s.cwd == s.cwd and last.s.attached == s.attached then
			last.count += 1
		else
			table.insert(shown, { s = s, count = 1 })
		end
	end
	local taken: { [number]: boolean } = {}
	for _, item in shown do
		local s = item.s
		local pane = pane_of(cx, s, taken)
		if pane then
			taken[pane] = true
		end
		-- The pane's title names a chat only when the row is one session.
		local title = if pane and item.count == 1 then pane_title(cx, pane, s.harness) else nil
		-- Where it runs: harness, directory, chat title, graph and role number; the name comes first.
		local where = s.harness .. "  " .. short_path(s.cwd)
		if title and #s.places > 0 then
			where ..= "  «" .. title .. "»"
		end
		if #s.places > 0 then
			local p = s.places[1]
			where ..= "  " .. p.realm .. (if p.karta then " #" .. p.karta else "")
		end
		local first: Node
		if #s.places > 0 then
			first = place_line(s.places[1])
		else
			-- No place in a graph: the chat title, if the pane has one, is the only name; else the harness.
			local head: { any } = if title
				then { ui.span(title, "strong"), ui.span("  " .. where, "muted") }
				else { ui.span(s.harness), ui.span("  " .. short_path(s.cwd), "muted") }
			if item.count > 1 then
				table.insert(head, ui.span("  ×" .. tostring(item.count), "muted num"))
			end
			first = ui.text(head)
		end
		local row: { Node } = { first }
		if pane then
			table.insert(row, 1, button("↗", "jump=" .. tostring(pane), "accent"))
		end
		local body: { Node } = { ui.row(row) }
		if #s.places > 0 then
			local meta: { any } = { ui.span(where, "muted") }
			if not s.attached then
				table.insert(meta, ui.span("  отцеплена", "warning"))
			end
			table.insert(body, ui.text(meta))
			for i = 2, #s.places do
				table.insert(body, place_line(s.places[i]))
			end
		elseif not s.attached then
			table.insert(body, ui.text(ui.span("отцеплена", "warning")))
		end
		local node = ui.col(body)
		if pane then
			node = clickable(node, "s:" .. s.id, "jump=" .. tostring(pane))
		end
		table.insert(rows, node)
	end
	if #rows == 0 then
		table.insert(rows, ui.text(ui.span("На мосту нет сессий.", "muted")))
	end
	return foldable("agents", { ui.span("Агенты ", "strong"), ui.span(tostring(#sessions), "muted num") }, rows)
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

local function waiting_count(): number
	local total = 0
	for _, r in realms or {} do
		total += #(r.mine or {})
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
	local roles: { Node } = {}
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
			if m.what == "вопрос" or string.sub(key, 1, 4) == "ask:" then
				table.insert(asks, row)
			elseif m.what == "приглашение" or string.sub(key, 1, 7) == "invite:" then
				table.insert(invites, row)
				gone = gone or m.asker_live == false
			else
				table.insert(other, row)
			end
		end
		for _, q in r.calling or {} do
			table.insert(roles, clickable(
				ui.text({
					ui.span(q.role),
					ui.span("  " .. r.addr, "muted"),
					ui.span("  вопросов: " .. tostring(q.n), "warning num"),
				}),
				"q:" .. r.addr .. ":" .. tostring(q.karta),
				"node=" .. r.addr .. " " .. tostring(q.karta) .. " around"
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
	group("Вопросы на твои роли в графе", roles)
	local total = #asks + #invites + #other
	table.insert(head, ui.span("  " .. tostring(total), if total > 0 then "warning num" else "muted num"))
	if total == 0 and #roles == 0 then
		table.insert(rows, ui.text(ui.span("Ничего не ждёт.", "muted")))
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
	local quiet: { string } = {}
	local unread: { string } = {}
	for _, r in realms :: { Realm } do
		local open = r.open or {}
		local abandoned = r.abandoned or {}
		if r.error then
			table.insert(unread, r.addr)
		elseif #open == 0 and #abandoned == 0 then
			table.insert(quiet, r.addr)
		else
			local lines: { Node } = {}
			for _, c in open do
				table.insert(lines, case_line(r, c, false))
			end
			if #abandoned > 0 then
				-- A section's `collapsed` prop did not fold it in a canvas, so the panel keeps the toggle itself.
				local shown = show_abandoned[r.addr] == true
				table.insert(lines, clickable(
					ui.text(ui.span((if shown then "▾ " else "▸ ") .. "брошены с остатком: " .. tostring(#abandoned), "muted")),
					"ab:" .. r.addr,
					"abandoned=" .. r.addr
				))
				if shown then
					for _, c in abandoned do
						table.insert(lines, case_line(r, c, true))
					end
				end
			end
			table.insert(children, foldable("realm:" .. r.addr, {
				ui.span(r.addr, "strong"),
				ui.span("  " .. r.title, "muted"),
				ui.span("  открыто " .. tostring(#open), if #open > 0 then "accent" else "muted"),
				ui.span("  "),
				ui.link("обзор", GRAPH_URL .. r.addr, "muted"),
			}, lines, true))
		end
	end
	if #quiet > 0 then
		local spans: { any } = { ui.span("Без открытых дел: ", "muted") }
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

-- What was said, as a conversation: each message a card with its text as markdown; entries, invitations and
-- other bare events between messages stay one quiet line each.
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
		if e.body or e.record then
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

-- A node through one lens, or a graph's overview: a head card (lenses as links, so the row wraps), then the
-- reading line by line with its #N and №N as links; the node's own text as markdown.
local function page_view(p: Page): Node
	local head: { any } = {}
	if p.n then
		table.insert(head, ui.span("#" .. tostring(p.n) .. "  ", "accent"))
	end
	table.insert(head, ui.span(p.title or (if p.n then "узел" else "граф"), "strong"))
	if p.kind then
		table.insert(head, ui.span("  " .. (p.kind :: string), "muted"))
	end
	table.insert(head, ui.span("  " .. p.realm, "muted"))
	local children: { Node } = {}
	if p.n then
		local tabs: { any } = {}
		for k, l in LENSES do
			if k > 1 then
				table.insert(tabs, ui.span("  ·  ", "muted"))
			end
			table.insert(tabs, if l[1] == p.lens then ui.span(l[2], "strong accent") else ui.link(l[2], LENS_URL .. l[1], "muted"))
		end
		table.insert(children, ui.text(tabs))
	end
	local out: { Node } = { ui.card(head, children) }
	if p.error then
		table.insert(out, ui.text(ui.span(p.error :: string, "warning")))
	elseif not p.lines then
		table.insert(out, ui.text(ui.span("Читаю…", "muted")))
	else
		local run: { Node } = {}
		local function flush()
			if #run > 0 then
				table.insert(out, ui.lines(run))
				run = {}
			end
		end
		for _, l in p.lines :: { Line } do
			if l.md then
				flush()
				table.insert(out, ui.md(l.md :: string))
			elseif (l.t or "") == "" then
				table.insert(run, ui.text(""))
			else
				local spans = linked(l.t :: string, p.realm, if l.h then "strong" else nil)
				if (l.d or 0) > 0 then
					table.insert(spans, 1, ui.span(string.rep(INDENT, l.d :: number)))
				end
				table.insert(run, ui.text(spans))
			end
		end
		flush()
	end
	return ui.col(out)
end

local function view(cx: WindowCx): Node
	local here = top()
	if here and here.case then
		return detail_view(here.case :: Detail)
	elseif here and here.page then
		return page_view(here.page :: Page)
	end
	return ui.col({ mine_view(), agents_view(cx), cases_view() })
end

-- The bottom bar stays in sight however far the view is scrolled; it keeps only what you press, so it stays one line.
local function dock(): Node
	local here = top()
	if not here then
		return ui.row({
			button("обновить", "refresh", "muted"),
			button("граф…", "graphs", "muted"),
			button("найти…", "search", "muted"),
		})
	end
	local bar: { Node } = { button("← назад", "back", "accent") }
	if #stack > 1 then
		table.insert(bar, button("⌂", "home", "muted"))
	end
	if here.case then
		table.insert(bar, button(if newest_first then "↑ новое сверху" else "↓ по порядку", "order", "muted"))
	end
	table.insert(bar, button("найти…", "search", "muted"))
	table.insert(bar, button("обновить", "reload", "muted"))
	return ui.row(bar)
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
		else
			agents_error = "Мост: " .. tostring(err)
		end
		if cx then
			redraw(cx)
		end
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
			p.error = nil
		else
			p.error = tostring(err)
		end
		if cx and top() == screen then
			redraw(cx)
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
	local realm = here and ((here.page and (here.page :: Page).realm) or (here.case and (here.case :: Detail).realm))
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

-- Agents every 5 s, cases every 10 min, only while the canvas is open in this window.
local function poll(cx: WindowCx)
	if polling then
		return
	end
	polling = true
	local since_cases = 0
	load_agents()
	load_cases()
	local function tick(tcx: WindowCx?)
		if not tcx or not canvas_pane(tcx) then
			polling = false
			return
		end
		since_cases += AGENTS_MS
		load_agents()
		if since_cases >= CASES_MS then
			since_cases = 0
			load_cases()
		end
		tern.timer(AGENTS_MS, tick)
	end
	tern.timer(AGENTS_MS, tick)
end

tern.command({
	id = "open",
	title = "Iskron: панель агентов и дел",
	icon = "user",
	run = function(cx)
		local pane = canvas_pane(cx)
		if pane then
			cx.layout:focus(pane)
		else
			local opened, err = cx.canvas:open({
				title = TITLE,
				about = "Агенты моста iskron-bridge всех харнессов и открытые дела графов. Только чтение: "
					.. "клик по агенту переводит в его вкладку, клик по делу показывает его журнал.",
				view = view(cx),
				dock = dock(),
				how = "beside",
				focus = false,
			})
			if not opened then
				cx:toast("error", "Панель Искрона не открылась", err)
				return
			end
		end
		poll(cx)
	end,
})
-- ⌘⇧I is Tern's inbox; three modifiers keep clear of the app's own chords, as the SDK examples do.
tern.bind(if tern.runtime.os == "macos" then "cmd+alt+shift+i" else "ctrl+alt+shift+i", "plugin.iskron.open")

-- Links the panel draws: fold heads, nodes (#N), cases (№N), graph overviews and a node's lenses.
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
	local lens = string.match(url, "^iskron%-panel://lens/(%a+)$")
	if lens then
		local here = top()
		if here and here.page then
			local p = here.page :: Page
			open_page(p.realm, p.n, lens, p)
			redraw(cx)
		end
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
	elseif act == "abandoned" and value then
		show_abandoned[value] = not show_abandoned[value]
		redraw(cx)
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
local function start(cx: WindowCx?)
	if cx and canvas_pane(cx) then
		poll(cx)
	end
	if not background then
		background = true
		if not polling then
			load_cases()
		end
		tern.timer(IDLE_CASES_MS, background_tick)
	end
end
tern.on("window_start", start)
tern.timer(0, start)

-- Status bar: what waits for you; a click opens the panel.
tern.chrome.status(function(_pane)
	local text = "Искрон"
	local tone = "muted"
	local n = waiting_count()
	if n > 0 then
		text ..= " · ждёт тебя " .. tostring(n)
		tone = "warn"
	end
	return { { text = text, icon = "user", tone = tone, command = "plugin.iskron.open" } }
end)
