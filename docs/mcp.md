# foreman-mcp

`foreman-mcp` is the stdio MCP server of the `foreman` Claude Code plugin (`plugin/`). It reads and writes the
Foreman database through `ForemanStore`, the same code the app uses.

- Server code: `Packages/ForemanKit/Sources/foreman-mcp/main.swift`, the SDK wiring only.
- Tools: `Packages/ForemanKit/Sources/ForemanMCPCore`. `ForemanSession` holds the tool specs and handlers and has
  no MCP SDK dependency. Tests: `Tests/ForemanMCPCoreTests`.

## Environment

| variable | set by | effect |
|---|---|---|
| `FOREMAN_DB` | Execute, tests | Database path. Default: `~/Library/Application Support/Foreman/foreman.db`. |
| `FOREMAN_FEATURE_ID` | Execute | The feature the session works on. Every tool's `id` defaults to it; `context` briefs on it. |
| `FOREMAN_SESSION_ID` | Execute | The claude `--session-id`. Notes and status changes are authored `claude:<first 8 chars>`; without it, `claude`. |
| `FOREMAN_MCP_BIN` | developers | The plugin launcher (`plugin/bin/foreman-mcp`) runs this binary instead of `/Applications/Foreman.app/Contents/Helpers/foreman-mcp`. |

## Tools

Results are text: a one-line summary and/or JSON (snake_case keys, ISO 8601 dates). Lists are JSON arrays with one
compact row per line. A failed call returns `isError: true` and a message meant for Claude. Unknown arguments are
rejected.

| tool | arguments | result |
|---|---|---|
| `list_projects` | none | Rows: `id`, `name`, `repo_path`, `done_kind`, `use_worktree`, `max_parallel`, `features` (count per status). |
| `list_features` | `project` (id or name; default: the cwd's project, or all projects if the cwd isn't in one), `status` (a status or an array of them) | Rows: `id`, `title`, `status`, `priority`, `project`, `branch`, `pr_url`, sorted by status, then priority. |
| `get_feature` | `id` (default `$FOREMAN_FEATURE_ID`) | `feature` (with its `model`/`effort` overrides, when set), `project` (`id`, `name`, `repo_path`, `done_kind`, and `model`/`effort` when set), `notes`, `runs` (each with the `model`/`effort` it started with, when any), `done_contract` (markdown). |
| `create_feature` | `title` (required), `body`, `acceptance`, `priority` (default 0), `status` (`idea` (default) or `ready`), `project` (default: the cwd's project), `model`, `effort` | The new feature. `created_by` is `claude`. |
| `update_feature` | `id` (default env), `status`, `title`, `body`, `acceptance`, `priority`, `branch`, `pr_url`, `model`, `effort`, `note` | The updated feature. Always enforces the done contract (see below). `note` is appended to the automatic status-change note; without a status change it is saved as a plain `note`. An empty `model` or `effort` clears that override. |
| `add_note` | `id` (default env), `body` (required), `kind` (`note` (default), `progress`, `question`) | Confirmation with the note id and author. |
| `add_project` | `repo_path` (default: the cwd), `name` (default: the repo folder's name) | The new project. The main checkout is recorded, even when the path is in a linked worktree. |
| `get_project` | `project` (id or name; default: the cwd's project) | The project's settings: repo path, `use_worktree`, `model`, `effort` (when set), `extra_claude_args`, `done_kind`, `done_checklist`, `max_parallel`. |
| `update_project` | `project` (default: the cwd's project), any of `name`, `use_worktree`, `model`, `effort` (empty clears either), `extra_claude_args`, `done_kind` (`pr`/`commit`/`manual`), `done_checklist` (empty resets to the default), `max_parallel` (1–16) | The updated project. Only the fields passed change. Notes when `extra_claude_args` holds a `--model`/`--effort`. |

### Model and effort

`model` is free text: an alias (`opus`, `sonnet`, `haiku`, `fable`) or a full model id. It is trimmed, and blank
means unset. `effort` is one of `low`, `medium`, `high`, `xhigh`, `max` (`claude --effort`), case-insensitive. Any
other value is an error.

Execute resolves each setting on its own, in the order feature > bulk Execute batch override > project > the app's
global default (Settings) > none. The resolver is `SettingLayers` / `SessionSettings.resolve` in `ForemanStore`. A
resolved value is passed as `--model` / `--effort`, and the same option in the project's `extra_claude_args` is then
dropped. An unset one passes no flag, so with nothing set the command line is the same as before these settings
existed. Each run records what it started with (`runs.model`, `runs.effort`). Resume passes those recorded values, not
the current settings.

Statuses on the wire are the raw values `idea`, `ready`, `in_progress`, `review`, `done`, `dropped`.

### The done contract

`update_feature` calls `FeatureStore.updateFeature(…, enforceContract: true)`. Moving into `review` or `done` checks
the project's `DoneContract` against the feature *after* the change. A `pr` project needs `pr_url`, a `commit`
project needs `branch`, and `manual` needs nothing. So one call with `branch`, `pr_url` and `status: "review"`
passes. A violation is returned as a tool error whose text is the `DoneContractViolation` description, for example:

> This project's definition of done is an open pull request: record pr_url (and branch) before setting the status
> to review.

### Project from the cwd

`git rev-parse --path-format=absolute --git-common-dir` in the server's working directory gives the main
repository's `.git`, even from a linked worktree; its parent is the main checkout. If the common dir doesn't end in
`.git` (a bare repo, a submodule), `git rev-parse --show-toplevel` is used instead. The result is matched against
projects with `FeatureStore.project(repoPath:)`. The git call is an injectable `GitRunner` closure, so tests fake it.

## `foreman-mcp context`

With `$FOREMAN_FEATURE_ID` set, it prints a short markdown briefing: the feature's id, title and status, its
project, the definition of done and the last 5 notes. Without it, it prints nothing, exits 0 and doesn't open the
database. `context --hook` prints the same text wrapped as SessionStart hook JSON:

```json
{"hookSpecificOutput":{"additionalContext":"# Foreman feature #12: …","hookEventName":"SessionStart"}}
```

The plugin's SessionStart hook (`plugin/hooks/session-start.sh`) runs `bin/foreman-mcp context --hook` when
`FOREMAN_FEATURE_ID` is set. It never fails the session: on any error it writes to stderr and exits 0.

## Plugin layout

```
.claude-plugin/marketplace.json   local marketplace "foreman" → ./plugin
plugin/.claude-plugin/plugin.json name "foreman"
plugin/.mcp.json                  server "foreman": ${CLAUDE_PLUGIN_ROOT}/bin/foreman-mcp
plugin/bin/foreman-mcp            sh launcher: $FOREMAN_MCP_BIN, else the app's embedded copy, else an error
plugin/hooks/hooks.json           SessionStart → hooks/session-start.sh
plugin/skills/foreman/SKILL.md    when and how to use the tools
```

Install it locally: `claude plugin marketplace add <repo>` then `claude plugin install foreman@foreman`.

## Smoke test

```sh
cd Packages/ForemanKit && swift build --scratch-path .build/main --product foreman-mcp
( printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"1"}}}' \
    '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_projects","arguments":{}}}'
  sleep 1 ) | FOREMAN_DB=/tmp/foreman-smoke.db .build/main/debug/foreman-mcp
```

The SDK handles requests concurrently, so responses can arrive out of order. Wait for each response before sending
a call that depends on an earlier one.
