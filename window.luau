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
type Realm = {
	addr: string, rid: string, title: string, changed: string,
	open: { Case }?, abandoned: { Case }?, error: string?, mine: { Mine }?, mine_error: string?,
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

local TITLE = "Искрон"
local AGENTS_MS = 5000
local CASES_MS = 60000
-- With the panel closed, cases are still read this often so the status bar can say what waits for you.
local IDLE_CASES_MS = 300000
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
local detail: Detail? = nil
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
-- names the harness. The bridge reports no pane, so two such panes in one directory are told apart only by order.
local function pane_of(cx: WindowCx, s: Session): number?
	local words = words_of(s.harness)
	local ok, list = pcall(function()
		return cx.agents:list()
	end)
	if ok then
		for _, a in list do
			if a.cwd == s.cwd and a.state ~= "exited" and mentions(a.command, words) then
				return a.pane
			end
		end
	end
	for _, p in cx.session:panes() do
		if p.cwd == s.cwd and (p.kind == "terminal" or p.kind == "agent") and (mentions(p.program, words) or mentions(p.title, words)) then
			return p.pane
		end
	end
	return nil
end

local function place_line(p: Place): Node
	local spans: { any } = {
		ui.span(if p.listening then "● " else "○ ", if p.listening then "success" else "muted"),
		ui.span(p.name, "mono"),
		ui.span("  " .. p.realm .. (if p.karta then " #" .. p.karta else ""), "muted"),
	}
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
	for _, item in shown do
		local s = item.s
		local pane = pane_of(cx, s)
		local head: { any } = {
			ui.span(s.harness, "strong"),
			ui.span("  " .. short_path(s.cwd), "muted"),
		}
		if item.count > 1 then
			table.insert(head, ui.span("  ×" .. tostring(item.count), "muted num"))
		end
		if not s.attached then
			table.insert(head, ui.span("  отцеплена", "warning"))
		end
		local row: { Node } = { ui.text(head) }
		if pane then
			table.insert(row, 1, button("↗", "jump=" .. tostring(pane), "accent"))
		end
		local body: { Node } = { ui.row(row) }
		for _, p in s.places do
			table.insert(body, place_line(p))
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

-- What waits for the human: items addressed to the seats he holds himself, across every graph.
local function mine_view(): Node
	local head: { any } = { ui.span("Ждёт тебя", "strong") }
	local rows: { Node } = {}
	if not realms then
		table.insert(rows, ui.text(ui.span(if cases_error then "Не прочитано." else "Читаю графы…", "muted")))
		return foldable("mine", head, rows)
	end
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
			table.insert(rows, clickable(
				ui.col({ ui.text(first), ui.text(second) }),
				"m:" .. r.addr .. ":" .. tostring(m.n) .. ":" .. (m.key or tostring(m.entry)),
				"case=" .. r.addr .. " " .. tostring(m.n)
			))
		end
	end
	local total = #rows
	table.insert(head, ui.span("  " .. tostring(total), if total > 0 then "warning num" else "muted num"))
	if total == 0 then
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
			}, lines, true))
		end
	end
	if #quiet > 0 then
		table.insert(children, ui.text(ui.span("Без открытых дел: " .. table.concat(quiet, ", "), "muted")))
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
		table.insert(items, { "узлы", table.concat(v.nodes, ", ") })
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
local function said_view(v: CaseView): { Node }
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
			table.insert(items, ui.card(head, { ui.md(text or "") }))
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
	for _, node in said_view(cv) do
		table.insert(children, node)
	end
	return ui.col(children)
end

local function view(cx: WindowCx): Node
	if detail then
		return detail_view(detail :: Detail)
	end
	return ui.col({ mine_view(), agents_view(cx), cases_view() })
end

-- The bottom bar stays in sight however far the view is scrolled.
local function dock(): Node
	if detail then
		-- The title heads the case itself; the bar keeps only what you press, so it stays one line.
		return ui.row({
			button("← назад", "back", "accent"),
			button(if newest_first then "↑ новое сверху" else "↓ по порядку", "order", "muted"),
			button("обновить", "reload", "muted"),
		})
	end
	return ui.row({ button("обновить", "refresh", "muted") })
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

-- `keep`: the case already shown, left in sight while it is read again.
local function open_case(realm: string, n: number, keep: Detail?)
	local d: Detail = {
		realm = realm, n = n, title = if keep then keep.title else case_title(realm, n) or "",
		ledger = keep and keep.ledger, said = keep and keep.said, view = keep and keep.view,
	}
	detail = d
	run_helper({ "read", realm, "№" .. tostring(n) }, 60000, function(value, err, cx)
		if detail ~= d then
			return
		end
		if value then
			d.ledger = value.ledger
			d.said = value.said
			d.view = value.view
			d.error = nil
		else
			d.error = tostring(err)
		end
		if cx then
			redraw(cx)
		end
	end)
end

-- Agents every 5 s, cases every 60 s, only while the canvas is open in this window.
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

tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	local id = string.match(link.url, "^iskron%-panel://fold/(.+)$")
	if not id then
		return nil
	end
	folded[id] = if folded[id] then nil else true
	pcall(tern.kv.set, "folded", folded)
	redraw(cx)
	return { handled = true }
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
	elseif act == "abandoned" and value then
		show_abandoned[value] = not show_abandoned[value]
		redraw(cx)
	elseif act == "order" then
		newest_first = not newest_first
		redraw(cx)
	elseif act == "reload" and detail then
		local d = detail :: Detail
		open_case(d.realm, d.n, d)
		redraw(cx)
	elseif act == "back" then
		detail = nil
		redraw(cx)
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
