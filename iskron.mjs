#!/usr/bin/env node
// Data for the Tern Iskron panel, read through the machine's iskron-bridge.
//   node iskron.mjs agents             live bridge sessions (local daemon, no network), each with the Tern pane its
//                                      harness runs in and each place's watchdog key, for the alarm
//   node iskron.mjs cases              open and abandoned cases of every graph (iskron_case at), and what waits
//                                      for the human: the addressed items on each seat he holds (iskron_orient board)
//   node iskron.mjs read REALM ROOM    one case: its ledger (read) and what was said (history, cursor kept),
//                                      raw and parsed for reading (short names, one entry per thing said)
//   node iskron.mjs node REALM N LENS  one node read one way: card (iskron_look) or a lens of iskron_orient
//   node iskron.mjs graph REALM        the graph's overview (iskron_orient without focus)
//   node iskron.mjs search REALM TEXT  nodes found by full text (iskron_search), one per row
//   node iskron.mjs questions REALM KARTA  the questions that call a role (vimarshas posed to it, not released)
// Prints one JSON object on stdout: {ok: true, ...} or {ok: false, error}.
import { execFile, spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const BRIDGE = process.env.ISKRON_BRIDGE_PATH?.trim() || join(homedir(), ".iskron-bridge", "iskron-bridge.mjs");
// The bridge names a session's harness after the MCP client; the panel filters its own sessions out by it.
const CLIENT = "tern-iskron";
const CALL_MS = 30_000;
const PARALLEL = 4;

// Exit only once stdout has drained: on macOS a pipe write is async, and
// exiting early cuts the JSON at the pipe buffer (64 KiB) with status 0.
function done(value) {
	process.stdout.write(JSON.stringify(value), () => process.exit(0));
}

// The key `watchdog-exit` takes for a place: "<name>--<karta>--<realm with @ and / as _>", as the BB plugin builds it.
function watchKey(name, karta, realm) {
	const key = `${String(name).trim()}--${String(karta).trim().replace(/^#/u, "")}--${String(realm).trim().replace(/^@/u, "_").replace(/\//gu, "_")}`;
	return /^[A-Za-z0-9._:@/-]+--[0-9]+--[A-Za-z0-9._-]+$/u.test(key) && !key.includes("..") ? key : null;
}

// Parent of every process, read once: the bridge names no pane, but its thin process runs under the harness, which
// runs in a Tern pane.
function parents(cb) {
	execFile("ps", ["-A", "-o", "pid=,ppid="], { timeout: 10_000, maxBuffer: 16 << 20 }, (err, stdout) => {
		const up = new Map();
		if (!err) {
			for (const line of stdout.split("\n")) {
				const [pid, ppid] = line.trim().split(/\s+/u).map(Number);
				if (pid > 0 && ppid >= 0) up.set(pid, ppid);
			}
		}
		cb(up);
	});
}

function chainOf(up, pid) {
	const chain = [];
	for (let p = up.get(pid); p && p > 1 && chain.length < 16; p = up.get(p)) chain.push(p);
	return chain;
}

// TERN_PANE of each pid that has it. Tern gives every program it starts in a pane that pane's id this way, and the
// processes below inherit it. Linux: /proc; macOS: `ps -E`, which shows the environment of the user's own processes.
function envPanes(pids, cb) {
	const found = new Map();
	if (pids.length === 0) return cb(found);
	if (process.platform === "linux") {
		for (const pid of pids) {
			try {
				const m = /(?:^|\0)TERN_PANE=(\d+)(?:\0|$)/u.exec(readFileSync(`/proc/${pid}/environ`, "latin1"));
				if (m) found.set(pid, Number(m[1]));
			} catch {}
		}
		return cb(found);
	}
	// ps exits 1 when one of the pids is gone; the others' lines are still printed.
	execFile("ps", ["-wwE", "-o", "pid=,command=", "-p", pids.join(",")], { timeout: 10_000, maxBuffer: 64 << 20 }, (_err, stdout) => {
		for (const line of String(stdout ?? "").split("\n")) {
			const m = /^\s*(\d+)\s.*\sTERN_PANE=(\d+)(?:\s|$)/u.exec(line);
			if (m) found.set(Number(m[1]), Number(m[2]));
		}
		cb(found);
	});
}

// The Tern pane of each session's harness, by thin pid: the TERN_PANE of the bridge's thin process, else of its
// nearest parent that has one (a harness may start its MCP servers with a trimmed environment); null outside Tern.
function panesOf(status, cb) {
	parents((up) => {
		const chains = new Map();
		for (const s of status.sessions ?? []) {
			if (typeof s.thin_pid === "number") chains.set(s.thin_pid, [s.thin_pid, ...chainOf(up, s.thin_pid)]);
		}
		envPanes([...new Set([...chains.values()].flat())], (byPid) => {
			const panes = new Map();
			for (const [thin, chain] of chains) panes.set(thin, chain.map((p) => byPid.get(p)).find((p) => p !== undefined) ?? null);
			cb(panes);
		});
	});
}

function agents() {
	execFile(process.execPath, [BRIDGE, "status", "--json"], { timeout: 15_000, maxBuffer: 16 << 20 }, (err, stdout) => {
		if (err) return done({ ok: false, error: `bridge status: ${err.message}` });
		let status;
		try {
			status = JSON.parse(stdout);
		} catch {
			return done({ ok: false, error: "bridge status: not JSON" });
		}
		panesOf(status, (panes) => report(status, panes));
	});
}

function report(status, panes) {
	const sessions = (status.sessions ?? [])
		.filter((s) => s.harness !== CLIENT)
		.map((s) => ({
			id: s.local_id,
			harness: s.harness ?? "?",
			cwd: s.cwd ?? "",
			attached: !!s.attached,
			build: s.build ?? "",
			pane: panes.get(s.thin_pid) ?? null,
			places: (s.places ?? []).map((p) => ({
				name: p.name,
				realm: p.realm,
				karta: p.karta,
				primary: !!p.primary,
				listening: !!p.listening,
				satellite: !!p.satellite_of,
				last: p.last_work_at ?? null,
				pending: p.pulse?.pending ?? null,
				orchestra: !!p.orchestra,
				key: watchKey(p.name ?? "", p.karta ?? "", p.realm ?? ""),
			})),
		}));
	done({ ok: true, daemon: status.daemon?.build ?? null, sessions });
}

// A minimal MCP stdio client of the bridge, limited to the tools the panel reads.
function mcp() {
	const child = spawn(
		process.execPath,
		[BRIDGE, "--no-browser", "--tools", "iskron_realm,iskron_case,iskron_orient,iskron_me,iskron_look,iskron_search,iskron_channel"],
		{ stdio: ["pipe", "pipe", "ignore"] },
	);
	const waiting = new Map();
	let next = 0;
	let buf = "";
	child.stdout.setEncoding("utf8");
	child.stdout.on("data", (chunk) => {
		buf += chunk;
		let nl;
		while ((nl = buf.indexOf("\n")) >= 0) {
			const line = buf.slice(0, nl);
			buf = buf.slice(nl + 1);
			let msg;
			try {
				msg = JSON.parse(line);
			} catch {
				continue;
			}
			const w = msg.id !== undefined && waiting.get(msg.id);
			if (!w) continue;
			waiting.delete(msg.id);
			clearTimeout(w.timer);
			if (msg.error) w.reject(new Error(msg.error.message ?? "MCP error"));
			else w.resolve(msg.result);
		}
	});
	child.on("exit", () => {
		for (const w of waiting.values()) w.reject(new Error("bridge exited"));
		waiting.clear();
	});
	const send = (msg) => child.stdin.write(JSON.stringify({ jsonrpc: "2.0", ...msg }) + "\n");
	const request = (method, params) =>
		new Promise((resolve, reject) => {
			const id = ++next;
			const timer = setTimeout(() => {
				waiting.delete(id);
				reject(new Error(`${method}: no answer in ${CALL_MS / 1000} s`));
			}, CALL_MS);
			waiting.set(id, { resolve, reject, timer });
			send({ id, method, params });
		});
	return {
		async open() {
			await request("initialize", {
				protocolVersion: "2025-06-18",
				capabilities: {},
				clientInfo: { name: CLIENT, version: "0.1.0" },
			});
			send({ method: "notifications/initialized" });
		},
		async call(name, args) {
			const result = await request("tools/call", { name, arguments: args });
			const text = (result?.content ?? []).map((c) => c.text ?? "").join("");
			if (result?.isError) throw new Error(text.split("\n")[0] || `${name} failed`);
			return text;
		},
		close() {
			child.stdin.end();
			child.kill();
		},
	};
}

// "    @aleph/foresenta  r278  foresenta · 2026-12-07"
const REALM_LINE = /^\s+(@\S+)\s+(r\d+)\s+(.*?) · (\d{4}-\d\d-\d\d)\s*$/;
// "  №19 · Title · открыто · 2026-12-07 12:40Z[ · остаток: …]"; the title may itself hold " · ".
const CASE_LINE = /^\s+№(\d+) · (.*) · (\S+) · (\d{4}-\d\d-\d\d \d\d:\d\dZ)(?: · (?:остаток|remainder): (.*))?\s*$/;

function parseCases(text) {
	const open = [];
	const abandoned = [];
	let into = open;
	for (const line of text.split("\n")) {
		if (/^(Брошенные|Abandoned)/.test(line)) into = abandoned;
		else if (/^(Открытые|Open)/.test(line)) into = open;
		const m = CASE_LINE.exec(line);
		if (m) into.push({ n: Number(m[1]), title: m[2], state: m[3], at: m[4], rest: m[5] ?? null });
	}
	return { open, abandoned };
}

// Graph board: a role line "  #3 👤 Title · cases=…", then its seats "    @aleph · … standing="<id>")".
const ROLE_LINE = /^  #(\d+) (.*?) · cases=/;
const SEAT_LINE = /^    (@\S+) · .*standing="([^"]+)"/;

// The seats the human holds himself: holder is exactly his handle (agents carry "@handle:name"). His companion's
// seat is the companion agent's, not his.
function humanSeats(board, handle) {
	const seats = [];
	let role = null;
	for (const line of board.split("\n")) {
		const r = ROLE_LINE.exec(line);
		if (r) {
			role = { karta: r[1], title: r[2] };
			continue;
		}
		const s = SEAT_LINE.exec(line);
		if (s && role && s[1] === handle && !role.title.includes(`Спутник ${handle}`)) {
			seats.push({ id: s[2], karta: role.karta, role: role.title });
		}
	}
	return seats;
}

// Every role's title by its number, from the same graph board: the panel names agents by the role they stand in.
function roleTitles(board) {
	const roles = {};
	for (const line of board.split("\n")) {
		const r = ROLE_LINE.exec(line);
		if (r) roles[r[1]] = r[2];
	}
	return roles;
}

// Seat board, section "На месте: показано N из M": one line per item addressed to the seat, e.g.
// "  №2 · ждут = частично · зовёт @aleph:x #9 «🤖 Coding agent» · [5] · приглашение: @aleph #8 👤 … · state=open ·
//  asker_live=false · chain=1 · iskron_case(…, key="invite:…")".
function addressed(board, seat) {
	const items = [];
	let inside = false;
	for (const line of board.split("\n")) {
		if (!line.startsWith(" ")) {
			inside = /^(На месте|On seat)/.test(line);
			continue;
		}
		const m = inside && /^  №(\d+) · (.*)$/.exec(line);
		if (!m) continue;
		const parts = m[2].split(" · ");
		const field = (re) => parts.map((p) => re.exec(p)).find(Boolean);
		const kind = field(/^(.+?) = (.+)$/);
		const by = field(/^зовёт (?:\S+ #\d+ «(.+)»|(.+))$/);
		const what = field(/^(приглашение|вопрос|ответ|предложение\S*|\S+): (.+)$/);
		const said = what ? (WHAT_RU[what[1]] ?? what[1]) : null;
		const entry = field(/^\[(\d+)\]$/);
		const key = /key="([^"]+)"/.exec(line);
		items.push({
			n: Number(m[1]),
			kind: kind ? kind[1] : null,
			what: said,
			by: by ? by[1] ?? by[2] : null,
			entry: entry ? Number(entry[1]) : null,
			// false: whoever asked has left; the item still waits, but nobody is listening for the answer.
			asker_live: /asker_live=true/.test(line) ? true : /asker_live=false/.test(line) ? false : null,
			role: seat.role,
			key: key ? key[1] : null,
		});
	}
	return items;
}

// The board names some items by the case verb that made them.
const WHAT_RU = { ask: "вопрос", invite: "приглашение", answer: "ответ", propose_close: "предложение закрыть" };

// Graph board, sections «Ждут ведущего» ("  №21 Title · в нём никто не сидит") and «Дела»
// ("  №20 Title · ведущий не назван · open.count=4 · signs=ownerless, lead_gone"). A case waiting for a lead, or one
// whose lead is gone, has nobody to move it: the panel moves it out of sight with whatever waits in it.
function caseStates(board) {
	const states = {};
	let section = null;
	for (const line of board.split("\n")) {
		if (!line.startsWith(" ")) {
			section = /^Ждут ведущего/.test(line) ? "lead" : /^Дела:/.test(line) ? "cases" : null;
			continue;
		}
		const m = section && /^  №(\d+) (.*)$/.exec(line);
		if (!m) continue;
		const s = (states[m[1]] ??= { stale: false, lead: null });
		if (section === "lead") s.stale = true;
		const signs = / · signs=(.+?)(?: · |\s*$)/.exec(m[2]);
		if (signs && /\blead_gone\b/.test(signs[1])) s.stale = true;
		const lead = / · ведёт: (.+?) · /.exec(m[2]);
		if (lead) s.lead = lead[1];
	}
	return states;
}

// The questions a role is asked in the graph: vimarshas posed to it, «ОЧЕРЕДЬ (зовут: N, …» of its overview.
const QUEUE = /^ОЧЕРЕДЬ \(зовут: (\d+)/m;

// What is addressed to the human's own seats (invitations, questions, proposals) and how many questions stand
// posed to each role he holds.
async function mine(c, realm, handle) {
	const graph = await c.call("iskron_orient", { realm, lens: "board", scope: "graph" });
	const seats = humanSeats(graph, handle);
	const states = caseStates(graph);
	const items = [];
	const calling = [];
	const seen = new Set();
	for (const seat of seats) {
		const board = await c.call("iskron_orient", { realm, lens: "board", standing: seat.id });
		for (const item of addressed(board, seat)) {
			const id = `${item.n} ${item.key ?? item.entry}`;
			if (seen.has(id)) continue;
			seen.add(id);
			// Whoever called is gone and nobody leads the case: the item stands only because it was never declined.
			item.orphan = item.asker_live === false && !!states[item.n]?.stale;
			items.push(item);
		}
		if (calling.some((q) => q.karta === Number(seat.karta))) continue;
		const n = Number(QUEUE.exec(await c.call("iskron_orient", { realm, focus: `#${seat.karta}` }))?.[1] ?? 0);
		if (n > 0) calling.push({ karta: Number(seat.karta), role: seat.role, n });
	}
	return { items, calling, roles: roleTitles(graph), states };
}

async function cases() {
	const c = mcp();
	try {
		await c.open();
		const [list, who] = await Promise.all([
			c.call("iskron_realm", { action: "list" }),
			c.call("iskron_me", { action: "whoami" }),
		]);
		const handle = /handle (@\S+)/.exec(who)?.[1] ?? null;
		const realms = [];
		for (const line of list.split("\n")) {
			const m = REALM_LINE.exec(line);
			if (m) realms.push({ addr: m[1], rid: m[2], title: m[3], changed: m[4] });
		}
		let i = 0;
		const worker = async () => {
			while (i < realms.length) {
				const r = realms[i++];
				try {
					Object.assign(r, parseCases(await c.call("iskron_case", { action: "at", realm: r.addr })));
				} catch (e) {
					r.error = e.message;
					continue;
				}
				if (!handle) continue;
				try {
					const got = await mine(c, r.addr, handle);
					r.mine = got.items;
					r.calling = got.calling;
					r.roles = got.roles;
					for (const c of r.open ?? []) {
						const s = got.states[c.n];
						c.stale = !!s?.stale;
						c.lead = s?.lead ?? null;
					}
				} catch (e) {
					r.mine_error = e.message;
				}
			}
		};
		await Promise.all(Array.from({ length: PARALLEL }, worker));
		done({ ok: true, me: handle, realms });
	} catch (e) {
		done({ ok: false, error: e.message });
	} finally {
		c.close();
	}
}

// "@aleph:spiral.uk.opus-5.5" or "@aleph"; an agent's handle is its owner, a colon and its name.
const HANDLE = "@[A-Za-z0-9_-]+(?::[A-Za-z0-9_.-]*[A-Za-z0-9_-])?";
// A seat as the bridge prints it after a handle: "#4 «🤖 Стюард репо uk»".
const SEAT = " #\\d+ «([^»]*)»";

// Agents of one case read by their own names: the owner, a "root-<hex>" tail and the plain-word segments
// every agent of the case shares ("spiral.uk.") drop out. Two sessions of one name keep a bit of their root.
function shortNames(text) {
	const tails = new Map();
	const names = new Map();
	for (const h of new Set(text.match(new RegExp(HANDLE, "g")) ?? [])) {
		const colon = h.indexOf(":");
		if (colon < 0) names.set(h, h);
		else tails.set(h, h.slice(colon + 1).replace(/\.root-[0-9a-f]+$/, ""));
	}
	const split = [...new Set(tails.values())].map((t) => t.split("."));
	let common = 0;
	while (
		split.length > 1 &&
		split.every((s) => s.length > common + 1 && /^[A-Za-z_]+$/.test(s[common]) && s[common] === split[0][common])
	)
		common++;
	const uses = new Map();
	for (const [h, t] of tails) {
		const name = t.split(".").slice(common).join(".");
		names.set(h, name);
		uses.set(name, (uses.get(name) ?? 0) + 1);
	}
	for (const [h, name] of names) {
		const root = h.match(/\.root-([0-9a-f]{4})/);
		if (uses.get(name) > 1 && root) names.set(h, `${name}·${root[1]}`);
	}
	return names;
}

function parseCase(ledger, said) {
	const names = shortNames(`${ledger}\n${said}`);
	const name = (h) => names.get(h) ?? h;
	// The role is shown once per person in the case head, so a seat mention reads as the short name alone.
	const shorten = (text) => text.replace(new RegExp(`(${HANDLE})(?:${SEAT})?`, "g"), (_, h) => name(h));
	const roles = {};
	for (const m of `${ledger}\n${said}`.matchAll(new RegExp(`(${HANDLE})${SEAT}`, "g"))) roles[name(m[1])] = m[2];

	const view = { title: null, status: null, lead: null, members: [], waiting: null, nodes: [], roles, notes: [], said: [] };
	for (const line of ledger.split("\n")) {
		let m;
		if ((m = line.match(/^Дело №\d+ · (.*) — (\S+) · ведёт: (\S+)/))) {
			view.title = m[1];
			view.status = m[2];
			view.lead = name(m[3]);
		} else if ((m = line.match(/^\s*В деле: (.*?)(?: · ждут: (.*))?$/))) {
			view.members = [...new Set([...m[1].matchAll(new RegExp(HANDLE, "g"))].map((h) => name(h[0])))];
			if (m[2] && m[2].trim() !== "—") view.waiting = shorten(m[2].trim());
		} else if (/^\s*Узлы: /.test(line)) {
			view.nodes = [...new Set([...line.matchAll(/node=(#\d+ [^·]+?)\s*(?:·|$)/g)].map((n) => n[1]))];
		} else if (line.trim() && !line.includes("iskron_case(") && !/^\s*ведёт · /.test(line)) {
			// Lines telling an agent which call to make next are for agents, and the lead is in the head already;
			// the rest stays, shortened.
			view.notes.push(shorten(line.replace(/^ {2}/, "")));
		}
	}
	// A group heading ("Другие строки:") left with nothing under it goes too.
	view.notes = view.notes.filter((l, i, all) => !(l.endsWith(":") && !/^\s/.test(all[i + 1] ?? "")));

	// "  [7] 2026-12-07T12:09:12Z · FROM #4 «role» → TO #4 «role» · event", then the said text on following
	// lines: its first line indented by four, the rest as written.
	const entry = new RegExp(`^(${HANDLE})(?:${SEAT})?(?: → (${HANDLE})(?:${SEAT})?)?(?: · (.*))?$`);
	let cur = null;
	for (const line of said.split("\n")) {
		const m = line.match(/^ {2}\[(\d+)\] (\S+) · (.*)$/);
		if (m) {
			const p = m[3].match(entry);
			const event = p ? (p[5] ?? null) : m[3];
			// "[key] [what was done] = ok": one «было» of work, recorded under its key.
			const rec = event?.match(/^\[([^\]]+)\] \[(.*)\] = (\S+)$/);
			cur = {
				i: Number(m[1]),
				at: m[2],
				from: p ? name(p[1]) : null,
				to: p?.[3] ? name(p[3]) : null,
				event: event && !rec ? shorten(event) : null,
				raw: event,
				record: rec ? { key: rec[1], text: shorten(rec[2]), verdict: rec[3] } : null,
				lines: [],
			};
			view.said.push(cur);
		} else if (/^ {2}Курсор /.test(line)) {
			cur = null;
		} else if (cur) {
			cur.lines.push(line.replace(/^ {4}/, ""));
		}
	}
	const asks = new Map();
	const answers = new Map();
	for (const e of view.said) {
		const body = e.lines.join("\n").trim();
		e.body = body ? shorten(body) : null;
		delete e.lines;
		const card = cardOf(e.raw);
		delete e.raw;
		if (!card) continue;
		if (card.verb === "ask") {
			e.ask = { key: card.key, form: card.form, options: card.options, rec: card.rec, why: card.why,
				to: card.to && shorten(card.to), answer: null };
			asks.set(e.i, e);
		} else if (card.verb === "answer") {
			const ask = asks.get(card.reply)?.ask;
			const label = ask?.options.find((o) => o.id === card.choice)?.label;
			e.answer = { reply: card.reply, choice: card.choice, label: label ?? card.choice, accepted: false };
			if (ask) ask.answer = { from: e.from, at: e.at, choice: card.choice, label: e.answer.label, text: e.body, accepted: false };
			answers.set(e.i, { said: e, ask });
		} else {
			const a = answers.get(card.reply);
			e.ack = { reply: card.reply };
			if (a) {
				a.said.answer.accepted = true;
				if (a.ask?.answer) a.ask.answer.accepted = true;
			}
		}
	}
	return view;
}

// Forms whose choices the API fixes, so the card does not list them.
const FORM_OPTIONS = {
	yes_no: [{ id: "yes", label: "да" }, { id: "no", label: "нет" }],
	assignment: [{ id: "take", label: "беру" }, { id: "differs", label: "вижу иначе" }, { id: "not_mine", label: "не моё" }],
};

// A question card and its round as `history` prints the event, before names are shortened:
// "ask · KEY · form=choice · options=ID — LABEL; ID — LABEL · recommendation=вариант: ID — причина: WHY · to=… = частично",
// "answer · KEY · [5] · choice=ID · to=… = частично", "ack · KEY · [6] · … = ok".
function cardOf(event) {
	const m = event?.match(/^(ask|answer|ack) · (.*?)(?: = (\S+))?$/);
	if (!m) return null;
	const [key, ...parts] = m[2].split(" · ");
	const card = { verb: m[1], key, form: null, options: [], rec: null, why: null, to: null, reply: null, choice: null };
	for (const part of parts) {
		const f = part.match(/^([a-z_]+)=(.*)$/);
		if (!f) {
			const r = part.match(/^\[(\d+)\]$/);
			if (r) card.reply = Number(r[1]);
			continue;
		}
		const [, k, v] = f;
		if (k === "form") card.form = v;
		else if (k === "to") card.to = v;
		else if (k === "choice") card.choice = v;
		else if (k === "options")
			card.options = v.split("; ").map((o) => {
				const d = o.indexOf(" — ");
				return d < 0 ? { id: o, label: o } : { id: o.slice(0, d), label: o.slice(d + 3) };
			});
		else if (k === "recommendation") {
			card.rec = v.match(/вариант: (\S+)/)?.[1] ?? null;
			card.why = v.match(/причина: (.*)$/)?.[1] ?? null;
		}
	}
	if (card.options.length === 0 && FORM_OPTIONS[card.form]) card.options = FORM_OPTIONS[card.form];
	return card;
}

async function read(realm, room) {
	const c = mcp();
	try {
		await c.open();
		const [ledger, said] = await Promise.all([
			c.call("iskron_case", { action: "read", realm, room }),
			// keep_cursor: reading in the panel must not mark what was said as seen for the account's agents.
			c.call("iskron_case", { action: "history", realm, room, keep_cursor: true }),
		]);
		done({ ok: true, ledger, said, view: parseCase(ledger, said) });
	} catch (e) {
		done({ ok: false, error: e.message });
	} finally {
		c.close();
	}
}

async function withBridge(work) {
	const c = mcp();
	try {
		await c.open();
		done({ ok: true, ...(await work(c)) });
	} catch (e) {
		done({ ok: false, error: e.message });
	} finally {
		c.close();
	}
}

// A reading shaped for a person. A call the reading suggests to an agent is cut where it points ("…: iskron_…",
// "→ iskron_…") and the line dropped where the call is the sentence ("…есть iskron_stand…"); the node's body,
// fenced in ⟦…⟧, comes out as markdown with #N linked. #N and №N in the other lines the panel links itself.
const CALL = /iskron_\w+/;
const FOR_AGENTS = /^\s*(?:→ дальше|↳ Строки выше|ДВЕРИ|✦ |Стояния под разными именами|Войти: |Охват: )/;
const HEAD = /^[A-ZА-ЯЁ]{3,}[ A-ZА-ЯЁ]*(?=[\s:(—]|$)/;
const count = (s, ch) => s.split(ch).length - 1;

function linkNodes(text, realm) {
	return text.replace(/(^|[^\w#&/[])#(\d+)\b/g, (_, pre, n) => `${pre}[#${n}](iskron-panel://node/${realm}/${n})`);
}

function shape(text, realm) {
	// Lines of `{d, h?, t}` or `{md}`; `dress` reads them into a page.
	const lines = [];
	const src = text.split("\n");
	for (let i = 0; i < src.length; i++) {
		let line = src[i];
		const fence = /^(⟦+)$/.exec(line);
		if (fence) {
			const close = "⟧".repeat(fence[1].length);
			const body = [];
			while (++i < src.length && src[i] !== close) body.push(src[i]);
			lines.push({ md: linkNodes(body.join("\n"), realm) });
			continue;
		}
		if (FOR_AGENTS.test(line)) continue;
		const at = line.search(CALL);
		if (at >= 0) {
			let kept = line.slice(0, at);
			if (!kept.trim() || !/[:→—(]\s*$/.test(kept)) continue;
			kept = kept.replace(/[\s:→—(]+$/, "");
			while (count(kept, "(") > count(kept, ")")) kept = kept.slice(0, kept.lastIndexOf("(")).replace(/[\s:→—,]+$/, "");
			// "→ все роли и подроли" only pointed at the call.
			if (/^\s*→/.test(kept)) continue;
			line = kept;
		}
		if (!/[\p{L}\p{N}]/u.test(line)) {
			if (lines.length && lines.at(-1).t !== "") lines.push({ t: "" });
			continue;
		}
		const indent = /^ */.exec(line)[0].length;
		const t = line.slice(indent);
		lines.push(HEAD.test(t) ? { d: indent >> 1, h: true, t } : { d: indent >> 1, t });
	}
	while (lines.length && lines.at(-1).t === "") lines.pop();
	return lines;
}

// One node read one way. The card is iskron_look; the others are lenses of iskron_orient focused on it.
const LENSES = {
	card: (n) => ["iskron_look", { node_id: `#${n}`, breadcrumb: true }],
	around: (n) => ["iskron_orient", { focus: `#${n}` }],
	back: (n) => ["iskron_orient", { focus: `#${n}`, lens: "trace", direction: "backward" }],
	forward: (n) => ["iskron_orient", { focus: `#${n}`, lens: "trace", direction: "forward" }],
	questions: (n) => ["iskron_orient", { focus: `#${n}`, lens: "vimarshas" }],
	bianhua: (n) => ["iskron_orient", { focus: `#${n}`, lens: "bianhua" }],
	net: (n) => ["iskron_orient", { focus: `#${n}`, lens: "topology", depth: 1, arrow_types: "all" }],
};

// A shaped reading dressed for the page: sections (the outermost heads) with their depth taken off what is under
// them, sub-heads inside, and every line that names one node — "→ anga: 📡 Медиадиета (#216) [v1] — сбор…",
// "○ 🐦 X: … (#52) An/Ag/Ch → #3 👤 …", "🧪 Foresenta (#1, holon, Pt/Va/Ad, v1) — Рамка…" — split into what it is to
// this node, its title, its kind in words and the rest. Lines naming two nodes stay text.
const ARROW_RU = {
	anga: "часть", upadhi: "применяет", ahara: "требует", utpatti: "даёт", actor: "делает", posed_to: "кому",
	vimarsha_of: "о чём", arose_from: "возник из", steward: "опекает", addressed_by: "ответ", supersedes: "вместо",
};
const KIND_RU = {
	kriya: "действие", phenomenon: "феномен", karta: "роль", holon: "граница", bianhua: "превращение", vimarsha: "вопрос",
};
const REF = /^(.*?)\(#(\d+)(?:, ([^)]*))?\)(?: \[v\d+\])?(.*)$/u;
const PRE = /^([○✓⛔]\s+)?(?:([→←])\s+)?(?:([a-z_]+|прежде)(?: \(входящие\))?(?::| →)\s+)?/u;
const MODES = /^ [A-Z][a-z]\/[A-Z][a-z]\/[A-Z][a-z]\b/;
const ARROW_HEAD = /^(?:([→←]) )?([a-z_]+)(?: \(входящие\))?:\s*(.*)$/;
const GENRE_HEAD = /^\[(?:[\w-]+ · )?(.+?)\](?: \((\d+)\))?$/u;

function kindLabel(kind) {
	if (!kind) return null;
	const dot = kind.indexOf(" · ");
	return dot >= 0 ? kind.slice(dot + 3) : KIND_RU[kind.split(/[\s/]/)[0]] ?? kind;
}

function arrowLabel(dir, name) {
	const ru = ARROW_RU[name] ?? name;
	return dir === "←" ? `← ${ru}` : `${ru} →`;
}

function refOf(t) {
	if (t.includes("«")) return null;
	const m = REF.exec(t);
	// A second node before any " — " makes the line a sentence about two ("действие X (#49) применяет Y (#41)").
	if (!m || (m[4].includes("(#") && !/^(?: [A-Z][a-z]\/\S+)?(?: · стрелки \d+→ \d+←)? — /.test(m[4]))) return null;
	const p = PRE.exec(m[1]);
	const title = m[1].slice(p[0].length).trim();
	if (!title) return null;
	const ref = { n: Number(m[2]), title };
	const label = kindLabel(m[3]?.split(", ")[0]);
	if (label) ref.label = label;
	if (p[1]) ref.mark = p[1].trim();
	if (p[3]) ref.pre = arrowLabel(p[2], p[3]);
	else if (p[2]) ref.pre = p[2];
	const rest = m[4].replace(MODES, "").replace(/^ · стрелки \d+→ \d+←/, "");
	if (rest.startsWith(" — ")) ref.desc = rest.slice(3);
	else if (rest.startsWith(" → ")) ref.to = rest.slice(3);
	else if (rest.trim()) ref.extra = rest.trim().replace(/^·\s*/, "");
	return ref;
}

// "ПРЕВРАЩЕНИЯ 变化 (идёт, держим 5 · …):" → "Превращения 变化" and its note; a gloss in another script is dropped.
function headOf(t) {
	let s = t.replace(/:\s*$/, "");
	const notes = [];
	const count = /\s*\((\d+)\)$/.exec(s);
	if (count) {
		notes.push(count[1]);
		s = s.slice(0, count.index);
	}
	const paren = /^(.*?) \((.*)\)(?::\s*(.*))?$/.exec(s);
	if (paren) {
		s = paren[1];
		if (!/[\u0900-\u097F]/.test(paren[2])) notes.unshift(paren[2]);
		if (paren[3]) notes.push(paren[3]);
	} else {
		const colon = s.indexOf(": ");
		if (colon > 0) {
			notes.push(s.slice(colon + 2));
			s = s.slice(0, colon);
		}
	}
	s = s.replace(HEAD, (w) => w[0] + w.slice(1).toLowerCase());
	const head = { t: s.trim() };
	if (notes.length) head.note = notes.join(" · ");
	return head;
}

function subOf(t) {
	const genre = GENRE_HEAD.exec(t);
	if (genre) return genre[2] ? { t: genre[1], note: genre[2] } : { t: genre[1] };
	const arrow = ARROW_HEAD.exec(t);
	if (arrow && ARROW_RU[arrow[2]]) return arrow[3] ? { t: arrowLabel(arrow[1], arrow[2]), note: arrow[3] } : { t: arrowLabel(arrow[1], arrow[2]) };
	return headOf(t);
}

// The node's own state lines lead a reading; they go to the page's head, and the line naming the node itself goes.
function dress(lines, self) {
	const meta = {};
	const out = [];
	const heads = lines.filter((l) => l.h || (l.t?.endsWith(":") && !refOf(l.t)));
	const top = heads.length ? Math.min(...heads.map((l) => l.d)) : 0;
	let base = null;
	for (const l of lines) {
		if (l.md !== undefined) {
			out.push(l);
			continue;
		}
		const t = l.t;
		const ref = t ? refOf(t) : null;
		if (base === null) {
			const m = /^(Модусы: |состояние — |Проявлен как: |Носитель: )(.*)$/.exec(t);
			if (m) {
				const key = { "Модусы: ": "modes", "состояние — ": "state", "Проявлен как: ": "shown" }[m[1]];
				if (key) meta[key] = m[2];
				continue;
			}
			if (self && ref?.n === self) {
				meta.title ??= ref.title.replace(/^Окрестность: /, "");
				continue;
			}
		}
		const isHead = !ref && t && (l.h || t.endsWith(":"));
		if (isHead && l.d === top) {
			base = l.d + 1;
			out.push({ sec: true, ...headOf(t) });
			continue;
		}
		const d = Math.max(0, (l.d ?? 0) - (base ?? top));
		if (isHead || (!ref && t && GENRE_HEAD.test(t))) out.push({ d, sub: true, ...subOf(t) });
		else if (ref) out.push({ d, ref });
		else out.push({ d, t });
	}
	while (out[0]?.t === "") out.shift();
	return { meta, lines: out };
}

async function node(realm, n, lens) {
	if (!/^\d+$/.test(n) || !LENSES[lens]) return done({ ok: false, error: `usage: node REALM N ${Object.keys(LENSES).join("|")}` });
	await withBridge(async (c) => {
		const [tool, args] = LENSES[lens](n);
		const lines = shape(await c.call(tool, { realm, ...args }), realm);
		// The card's first line names the node: "🤖 Стюард репо uk (#4, karta 能, v9)".
		const head = lens === "card" ? /^(.*?) \(#\d+, ([^,)]+)/.exec(lines[0]?.t ?? "") : null;
		if (head) lines.shift();
		const { meta, lines: dressed } = dress(lines, Number(n));
		return {
			title: head?.[1] ?? meta.title ?? null, kind: kindLabel(head?.[2]), state: meta.state ?? null,
			modes: meta.modes ?? null, shown: meta.shown ?? null, lines: dressed,
		};
	});
}

async function graph(realm) {
	await withBridge(async (c) => {
		const lines = shape(await c.call("iskron_orient", { realm, include_schema: false }), realm);
		const head = /^ГРАФ: (.*?) \[/.exec(lines[0]?.t ?? "");
		if (head) lines.shift();
		return { title: head?.[1] ?? null, kind: "граф", lines: dress(lines, null).lines };
	});
}

// "  🗞 Поле _feed записи агента: вливать ли в движок (#84, vimarsha/samshaya · сомнение, Pt/Ag/Ch, v1) · стрелки 5→ 0←"
const FOUND = /^ {2}(.+?) \(#(\d+), ([^,)]+)/;

async function search(realm, q) {
	await withBridge(async (c) => {
		const text = await c.call("iskron_search", { realm, q, limit: 50 });
		const items = [];
		for (const line of text.split("\n")) {
			const m = FOUND.exec(line);
			if (m) items.push({ n: Number(m[2]), name: m[1], kind: m[3] });
		}
		const total = /^Найдено \d+ из (\d+)/m.exec(text);
		return { items, total: total ? Number(total[1]) : items.length };
	});
}

// The questions that call a role: vimarshas posed to it whose will is not released (visarjana) or accepted as is
// (upeksha), the same set its overview counts as «зовут». One line per question, its main arrows under it:
// "  📜 Можно ли клиентам: … (#311, vimarsha/samshaya · сомнение, An/Va/Ch, v2) · стрелки 3→ 0← — Медиа-модуль…"
// "     ↳ vimarsha_of → 📡 Медиа, Attention и LTM в платформе (MediaEvent v1) (#302, phenomenon) — пересказ…"
const CALLING_WILL = "chanda,adhimoksha,virodha";
const QUESTION = /^ {2}(.+?) \(#(\d+), vimarsha\/([\w-]+) · ([^,]+), [^,]+, v\d+\)(?: · стрелки \d+→ \d+←)?(?: — (.*))?$/;
const ARROW = /^ {5}↳ (\w+) → (.+?) \(#(\d+), [^)]+\)(?: — (.*))?$/;

async function questions(realm, karta) {
	if (!/^\d+$/.test(karta)) return done({ ok: false, error: "usage: questions REALM KARTA" });
	await withBridge(async (c) => {
		const items = [];
		let total = 0;
		for (let offset = 0; ; offset += 100) {
			const text = await c.call("iskron_search", {
				realm, q: "", node_type: "vimarsha", posed_to: karta, volitive_mode: CALLING_WILL,
				include_description: true, limit: 100, offset,
			});
			const found = /^Найдено (?:\d+ из )?(\d+)/m.exec(text);
			total = found ? Number(found[1]) : 0;
			const before = items.length;
			let item = null;
			for (const line of text.split("\n")) {
				const q = QUESTION.exec(line);
				if (q) {
					item = { n: Number(q[2]), title: q[1], genre: q[3], label: q[4], desc: q[5] ?? null, about: [], answers: [] };
					items.push(item);
					continue;
				}
				const a = item && ARROW.exec(line);
				if (!a) continue;
				const ref = { n: Number(a[3]), title: a[2] };
				if (a[1] === "vimarsha_of") item.about.push(ref);
				else if (a[1] === "addressed_by") item.answers.push(ref);
			}
			if (items.length >= total || items.length === before) break;
		}
		return { items, total };
	});
}

// Every place the account's agents hold, in every graph and on every machine: iskron_channel's list, which costs no
// Iskron usage (measured 2026-12-21). A place line, then its details:
// "  @aleph/foresenta · #253 📡 Стюард репо media 能 · @aleph:theo — живой · слушает · сокет был 2026-12-21T11:49:10Z"
// "     🪪 gemini-4-neon-high · build=…, harness=antigravity-client, …"   "     📊 контекст 119k · модель glm-5.3-flash · 6ч назад"
// "     💬 «медиадиета к 22.12» · 2026-12-21T11:41:05Z". The human's own seats (a bare @handle) are left out.
const PLACE_LINE = /^ {2}(@\S+) · #(\d+) (.+?) · (@\S+) — (.+)$/;

async function fleet() {
	await withBridge(async (c) => {
		const places = [];
		let p = null;
		for (const line of (await c.call("iskron_channel", { action: "list", realm: "*" })).split("\n")) {
			const m = PLACE_LINE.exec(line);
			if (m) {
				p = null;
				if (!m[4].includes(":")) continue;
				const [state, ...flags] = m[5].split(" · ");
				p = {
					realm: m[1],
					karta: m[2],
					role: m[3].replace(/\s+[能主]$/u, ""),
					holder: m[4],
					name: m[4].slice(m[4].indexOf(":") + 1),
					state,
					listening: flags.includes("слушает"),
					harness: null,
					model: null,
					ago: null,
					status: null,
					status_at: null,
				};
				places.push(p);
				continue;
			}
			if (!p) continue;
			let x;
			if ((x = /^\s+🪪 (.*)$/u.exec(line))) {
				p.harness = /harness=([^,\s]+)/.exec(x[1])?.[1] ?? null;
				p.model = /^([^=·,]+?) · /.exec(x[1])?.[1] ?? null;
			} else if ((x = /^\s+📊 (.*)$/u.exec(line))) {
				p.model ??= /модель (\S+)/.exec(x[1])?.[1] ?? null;
				p.ago = /· (\S+ назад)\s*$/.exec(x[1])?.[1] ?? null;
			} else if ((x = /^\s+💬 «(.*)» · (\S+)\s*$/u.exec(line))) {
				p.status = x[1];
				p.status_at = x[2];
			}
		}
		return { places };
	});
}

const [mode, ...args] = process.argv.slice(2);
if (mode === "agents") agents();
else if (mode === "cases") await cases();
else if (mode === "fleet") await fleet();
else if (mode === "read" && args.length === 2) await read(args[0], args[1]);
else if (mode === "node" && args.length === 3) await node(args[0], args[1], args[2]);
else if (mode === "graph" && args.length === 1) await graph(args[0]);
else if (mode === "search" && args.length === 2) await search(args[0], args[1]);
else if (mode === "questions" && args.length === 2) await questions(args[0], args[1]);
else done({ ok: false, error: "usage: iskron.mjs agents | fleet | cases | read REALM ROOM | node REALM N LENS | graph REALM | search REALM TEXT | questions REALM KARTA" });
