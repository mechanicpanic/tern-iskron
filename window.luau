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
type Detail = { realm: string, n: number, title: string, ledger: string?, said: string?, error: string? }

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

local function short_path(p: string): string
	if HOME ~= "" and string.sub(p, 1, #HOME) == HOME then
		return "~" .. string.sub(p, #HOME + 1)
	end
	return p
end

-- "2026-12-07T12:40:30.041Z" (UTC) → local "13:40" today, or "07.12" for older days.
local function when(iso: string?): string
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
	return os.date("%d.%m", at) :: string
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
	return ui.section({ ui.span("Агенты ", "strong"), ui.span(tostring(#sessions), "muted num") }, rows)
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
		return ui.section(head, rows)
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
	return ui.section(head, rows)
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
		return ui.section(head, children)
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
			table.insert(children, ui.card({
				ui.span(r.addr, "strong"),
				ui.span("  " .. r.title, "muted"),
				ui.span("  открыто " .. tostring(#open), if #open > 0 then "accent" else "muted"),
			}, lines))
		end
	end
	if #quiet > 0 then
		table.insert(children, ui.text(ui.span("Без открытых дел: " .. table.concat(quiet, ", "), "muted")))
	end
	if #unread > 0 then
		table.insert(children, ui.text(ui.span("Не прочитаны (нет доступа или ошибка): " .. table.concat(unread, ", "), "muted")))
	end
	return ui.section(head, children)
end

-- Multi-line tool text, one text node per line so line breaks survive.
local function text_block(text: string): Node
	local lines: { Node } = {}
	for line in string.gmatch(text .. "\n", "([^\n]*)\n") do
		table.insert(lines, ui.text(line))
	end
	return ui.lines(lines)
end

local function detail_view(d: Detail): Node
	local children: { Node } = {}
	if d.error then
		table.insert(children, ui.text(ui.span(d.error, "error")))
	elseif not d.ledger then
		table.insert(children, ui.text(ui.span("Читаю дело…", "muted")))
	else
		table.insert(children, ui.card(ui.span("Где дело стоит", "strong"), { text_block(d.ledger :: string) }))
		table.insert(children, ui.card(ui.span("Сказанное", "strong"), { text_block(d.said or "") }))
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
		local d = detail :: Detail
		return ui.row({
			button("← назад", "back", "accent"),
			ui.text({ ui.span(d.realm .. "  №" .. tostring(d.n) .. "  ", "muted"), ui.span(d.title, "strong") }),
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

local function open_case(realm: string, n: number)
	local title = case_title(realm, n) or ""
	local d: Detail = { realm = realm, n = n, title = title }
	detail = d
	run_helper({ "read", realm, "№" .. tostring(n) }, 60000, function(value, err, cx)
		if detail ~= d then
			return
		end
		if value then
			d.ledger = value.ledger
			d.said = value.said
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
