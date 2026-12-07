#!/usr/bin/env node
// Data for the Tern Iskron panel, read through the machine's iskron-bridge.
//   node iskron.mjs agents             live bridge sessions (local daemon, no network)
//   node iskron.mjs cases              open and abandoned cases of every graph (iskron_case at), and what waits
//                                      for the human: the addressed items on each seat he holds (iskron_orient board)
//   node iskron.mjs read REALM ROOM    one case: its ledger (read) and what was said (history, cursor kept),
//                                      raw and parsed for reading (short names, one entry per thing said)
// Prints one JSON object on stdout: {ok: true, ...} or {ok: false, error}.
import { execFile, spawn } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";

const BRIDGE = process.env.ISKRON_BRIDGE_PATH?.trim() || join(homedir(), ".iskron-bridge", "iskron-bridge.mjs");
// The bridge names a session's harness after the MCP client; the panel filters its own sessions out by it.
const CLIENT = "tern-iskron";
const CALL_MS = 30_000;
const PARALLEL = 4;

function done(value) {
	process.stdout.write(JSON.stringify(value));
	process.exit(0);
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
		const sessions = (status.sessions ?? [])
			.filter((s) => s.harness !== CLIENT)
			.map((s) => ({
				id: s.local_id,
				harness: s.harness ?? "?",
				cwd: s.cwd ?? "",
				attached: !!s.attached,
				build: s.build ?? "",
				places: (s.places ?? []).map((p) => ({
					name: p.name,
					realm: p.realm,
					karta: p.karta,
					primary: !!p.primary,
					listening: !!p.listening,
					satellite: !!p.satellite_of,
					last: p.last_work_at ?? null,
					pending: p.pulse?.pending ?? null,
				})),
			}));
		done({ ok: true, daemon: status.daemon?.build ?? null, sessions });
	});
}

// A minimal MCP stdio client of the bridge, limited to the tools the panel reads.
function mcp() {
	const child = spawn(process.execPath, [BRIDGE, "--no-browser", "--tools", "iskron_realm,iskron_case,iskron_orient,iskron_me"], {
		stdio: ["pipe", "pipe", "ignore"],
	});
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
		const entry = field(/^\[(\d+)\]$/);
		const key = /key="([^"]+)"/.exec(line);
		items.push({
			n: Number(m[1]),
			kind: kind ? kind[1] : null,
			what: what ? what[1] : null,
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

async function mine(c, realm, handle) {
	const seats = humanSeats(await c.call("iskron_orient", { realm, lens: "board", scope: "graph" }), handle);
	const items = [];
	const seen = new Set();
	for (const seat of seats) {
		const board = await c.call("iskron_orient", { realm, lens: "board", standing: seat.id });
		for (const item of addressed(board, seat)) {
			const id = `${item.n} ${item.key ?? item.entry}`;
			if (seen.has(id)) continue;
			seen.add(id);
			items.push(item);
		}
	}
	return items;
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
					r.mine = await mine(c, r.addr, handle);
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
	for (const e of view.said) {
		const body = e.lines.join("\n").trim();
		e.body = body ? shorten(body) : null;
		delete e.lines;
	}
	return view;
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

const [mode, ...args] = process.argv.slice(2);
if (mode === "agents") agents();
else if (mode === "cases") await cases();
else if (mode === "read" && args.length === 2) await read(args[0], args[1]);
else done({ ok: false, error: "usage: iskron.mjs agents | cases | read REALM ROOM" });
