#!/usr/bin/env node
// Data for the Tern Iskron panel, read through the machine's iskron-bridge.
//   node iskron.mjs agents             live bridge sessions (local daemon, no network)
//   node iskron.mjs cases              open and abandoned cases of every graph (iskron_case at)
//   node iskron.mjs read REALM ROOM    one case: its ledger (read) and what was said (history, cursor kept)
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
	const child = spawn(process.execPath, [BRIDGE, "--no-browser", "--tools", "iskron_realm,iskron_case"], {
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

async function cases() {
	const c = mcp();
	try {
		await c.open();
		const list = await c.call("iskron_realm", { action: "list" });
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
				}
			}
		};
		await Promise.all(Array.from({ length: PARALLEL }, worker));
		done({ ok: true, realms });
	} catch (e) {
		done({ ok: false, error: e.message });
	} finally {
		c.close();
	}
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
		done({ ok: true, ledger, said });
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
