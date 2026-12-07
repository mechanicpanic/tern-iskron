# tern-iskron

Iskron in Tern: one panel with the agents of every harness on this machine and the open cases of every graph. It only reads; nothing here writes to the graph.

Open it from the palette (`⌘⇧P`): **Iskron: панель агентов и дел**, with `⌥⇧⌘I`, or by clicking **Искрон** in the status bar.

- **Ждёт тебя** — what is addressed to you: the items on the seats you hold yourself (holder is exactly your handle, not an agent's `@you:name`; your companion's seat is left out), from the seat's board (`iskron_orient lens=board standing=…`) in every graph. Each row: case, graph, what it is (invitation, question…), who asked, on which of your roles, and `звавший ушёл` when the asker is gone. A click opens the case. The status bar shows the count (`Искрон · ждёт тебя N`).
- **Агенты** — every live session of the machine's `iskron-bridge` (Claude Code, omp, Antigravity, Hermes, Codex, OpenCode…), with its directory, its places (`●` listening, `○` not), how many items wait for it, and its last graph call. Sessions without a place in the same directory fold into one row (`×4`). `↗` (or a click on the row) focuses the Tern pane running that harness. The bridge does not report panes, so the plugin matches an agent block or terminal by directory and command; two such panes in one directory are told apart only by order, and harnesses whose bridge reports a non-project directory (Antigravity) get no `↗`.
- **Дела** — per graph, the open cases (`iskron_case at`), and the abandoned ones with a remainder folded under them. Graphs without cases and graphs that could not be read are listed on one line each. A click on a case opens it as a conversation: its title, state, who leads, who is in it and with what role, then what was said, newest first, one card per message with its text as markdown, and entries, invitations and other bare events as quiet one-liners. Agents go by short names (`opus-5.5`, not `@aleph:spiral.uk.opus-5.5`), times are local, and the hints the bridge writes for agents (`iskron_case(...)` calls) are left out. The bottom bar has `← назад`, the order toggle and `обновить`. Data comes from `read` and `history` with `keep_cursor`, so reading here leaves agents' unread markers alone; a history the parser cannot split is shown as the bridge printed it.

Each section, and each graph's card under **Дела**, folds and unfolds with a click on its title (`▾`/`▸`); the counts stay in the head. Folds are kept in the plugin's `kv.json`, so they survive refreshes, reloads and other windows.

Agents refresh every 5 s from the local bridge daemon (no network) while the panel is open; cases every 60 s through the bridge while it is open, every 5 min while it is closed (for the status bar).

## How it works

`window.luau` draws a Tern canvas and runs `iskron.mjs` with node. `iskron.mjs agents` reads `iskron-bridge.mjs status --json`; `cases` and `read` start the bridge as an MCP stdio server limited to `iskron_realm`, `iskron_case`, `iskron_orient` and `iskron_me`, under the client name `tern-iskron`, which the agents list leaves out. The bridge is `~/.iskron-bridge/iskron-bridge.mjs`, or `ISKRON_BRIDGE_PATH` in Tern's environment.

## Install

    git clone https://github.com/mechanicpanic/tern-iskron && tern plugin link tern-iskron

Requires Node 22+ and a signed-in `iskron-bridge` (`node ~/.iskron-bridge/iskron-bridge.mjs doctor`). For type checking, `tern plugin types .` writes `tern.d.luau` for luau-lsp.
