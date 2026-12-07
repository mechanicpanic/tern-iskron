# tern-iskron

Iskron in Tern: one panel with the agents of every harness on this machine and the open cases of every graph. It only reads; nothing here writes to the graph.

Open it from the palette: **Iskron: панель агентов и дел**.

- **Агенты** — every live session of the machine's `iskron-bridge` (Claude Code, omp, Antigravity, Hermes, Codex, OpenCode…), with its directory, its places (`●` listening, `○` not), how many items wait for it, and its last graph call. Sessions without a place in the same directory fold into one row (`×4`). `↗` (or a click on the row) focuses the Tern pane running that harness. The bridge does not report panes, so the plugin matches an agent block or terminal by directory and command; two such panes in one directory are told apart only by order, and harnesses whose bridge reports a non-project directory (Antigravity) get no `↗`.
- **Дела** — per graph, the open cases (`iskron_case at`), and the abandoned ones with a remainder folded under them. Graphs without cases and graphs that could not be read are listed on one line each. A click on a case shows where it stands (`read`) and what was said (`history` with `keep_cursor`, so reading here leaves agents' unread markers alone).

Agents refresh every 5 s from the local bridge daemon (no network); cases every 60 s through the bridge. Polling runs only while the panel is open.

## How it works

`window.luau` draws a Tern canvas and runs `iskron.mjs` with node. `iskron.mjs agents` reads `iskron-bridge.mjs status --json`; `cases` and `read` start the bridge as an MCP stdio server limited to `iskron_realm` and `iskron_case`, under the client name `tern-iskron`, which the agents list leaves out. The bridge is `~/.iskron-bridge/iskron-bridge.mjs`, or `ISKRON_BRIDGE_PATH` in Tern's environment.

## Install

    tern plugin link ~/Projects/vibes/tern-iskron

Requires Node 22+ and a signed-in `iskron-bridge` (`node ~/.iskron-bridge/iskron-bridge.mjs doctor`). For type checking, `tern plugin types .` writes `tern.d.luau` for luau-lsp.
