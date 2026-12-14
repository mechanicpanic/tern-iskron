# tern-iskron

Iskron in Tern: one panel with the agents of every harness on this machine and the open cases of every graph. It only reads; nothing here writes to the graph.

Open it from the palette (`⌘⇧P`): **Iskron: панель агентов и дел**, with `⌥⇧⌘I`, or by clicking **Искрон** in the status bar.

- **Ждёт тебя** — what is addressed to you: the items on the seats you hold yourself (holder is exactly your handle, not an agent's `@you:name`; your companion's seat is left out), from the seat's board (`iskron_orient lens=board standing=…`) in every graph. They are grouped: `Вопросы тебе` (`ask` cards), `Приглашения в дела`, `Прочее`, and `Вопросы на твои роли в графе` (the queue on your roles; a click opens the role's node). Each row: case, graph, what it is, who asked, on which of your roles, and `звавший ушёл` when the asker is gone. A click opens the case. The status bar shows the count (`Искрон · ждёт тебя N`).
- **Агенты** — every live session of the machine's `iskron-bridge` (Claude Code, omp, Antigravity, Hermes, Codex, OpenCode…), with its directory, its places (`●` listening, `○` not), how many items wait for it, and its last graph call. Sessions without a place in the same directory fold into one row (`×4`). `↗` (or a click on the row) focuses the Tern pane running that harness. The bridge does not report panes, so the plugin matches an agent block or terminal by directory and command; two such panes in one directory are told apart only by order, and harnesses whose bridge reports a non-project directory (Antigravity) get no `↗`.
- **Дела** — per graph, the open cases (`iskron_case at`), and the abandoned ones with a remainder folded under them. Graphs without cases and graphs that could not be read are listed on one line each. A click on a case opens it as a conversation: its title, state, who leads, who is in it and with what role, then what was said, newest first, one card per message with its text as markdown, and entries, invitations and other bare events as quiet one-liners. Agents go by short names (`opus-5.5`, not `@aleph:spiral.uk.opus-5.5`), times are local, and the hints the bridge writes for agents (`iskron_case(...)` calls) are left out. The bottom bar has `← назад`, the order toggle and `обновить`. Data comes from `read` and `history` with `keep_cursor`, so reading here leaves agents' unread markers alone; a history the parser cannot split is shown as the bridge printed it.
- **Узлы** — the panel never draws the whole graph. `обзор` on a graph's card under **Дела** (or `граф…` in the bottom bar) opens the graph's overview (`iskron_orient` without focus): root holons, ongoing transformations, top actions, roles, standing questions. Every `#N` and `№N` in a page, a case or a message is a link: `#N` opens the node's card (`iskron_look`) with lens tabs — `карточка`, `окрестность` (orient focus), `истоки` and `эстафета` (trace backward/forward), `вопросы` (vimarshas), `превращения` (bianhua), `сеть` (topology, depth 1); `№N` opens the case. `найти…` asks for a graph and words and lists matching nodes (`iskron_search`); picking one opens its card. `← назад` walks back through what you opened, `⌂` returns to the main view. Hints the bridge writes for agents (tool calls, `→` pointers) are left out of pages.

Each section, and each graph's card under **Дела**, folds and unfolds with a click on its title (`▾`/`▸`); the counts stay in the head. Folds are kept in the plugin's `kv.json`, so they survive refreshes, reloads and other windows.

Agents refresh every 5 s from the local bridge daemon (no network) while the panel is open; cases every 10 min through the bridge while it is open, every 30 min while it is closed (for the status bar), and at once on «обновить». Every cases read counts against your Iskron usage (`iskron_me usage`), about 30 units each.

## How it works

`window.luau` draws a Tern canvas and runs `iskron.mjs` with node. `iskron.mjs agents` reads `iskron-bridge.mjs status --json`; `cases`, `read`, `node`, `graph` and `search` start the bridge as an MCP stdio server limited to the read calls `iskron_realm`, `iskron_case`, `iskron_orient`, `iskron_me`, `iskron_look` and `iskron_search`, under the client name `tern-iskron`, which the agents list leaves out. The bridge is `~/.iskron-bridge/iskron-bridge.mjs`, or `ISKRON_BRIDGE_PATH` in Tern's environment.

## Install

    git clone https://github.com/mechanicpanic/tern-iskron && tern plugin link tern-iskron

Requires Node 22+ and a signed-in `iskron-bridge` (`node ~/.iskron-bridge/iskron-bridge.mjs doctor`). For type checking, `tern plugin types .` writes `tern.d.luau` for luau-lsp.
