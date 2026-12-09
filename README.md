# Foreman

A small Mac app for tracking feature work across your repos, which also starts Claude Code sessions to build those features.

- **Track** features per project (a git repo). Each feature has a markdown spec, acceptance criteria, a priority and a status: idea → ready → in progress → review → done (or dropped).
- **Execute** opens a Ghostty tab in the repo and runs `claude --dangerously-skip-permissions`. Claude gets a short prompt that points it at the feature. If the project uses worktrees, it also passes `--worktree feat-<id>-<slug>`.
- **Bulk Execute**: select several features (or choose *Execute all Ready*). Foreman opens one Ghostty window with a tab per feature. Each project has a cap on parallel sessions (`max parallel`); features over the cap wait in a queue and start as slots free up.
- **Definition of done** is set per project:
  - **Pull request opened** (default): a feature can't enter *review* without a PR URL, and becomes *done* when Foreman sees the PR merged (via `gh`).
  - **Committed on a branch**.
  - **Manual**.

  A feature can add its own acceptance criteria. Sessions are told the contract, and the MCP server enforces it.
- **Claude writes back** through the `foreman` Claude Code plugin. Its MCP server reads and updates the same SQLite database. Progress notes, questions, branches and PR links appear in the app within about a second.

## Install
```
scripts/install.sh
```
This builds `Foreman.app` (Release) with `foreman-mcp` embedded in `Contents/Helpers`, and installs it to `/Applications`. It then adds this repo as a local plugin marketplace and installs `foreman@foreman` for your user. Restart any running Claude Code sessions to pick up the plugin.

Requirements:
- Ghostty 1.4+, which has the AppleScript support Foreman uses.
- `claude` on your login shell's PATH.
- `gh` (signed in), for PR state.

The first Execute makes macOS ask whether Foreman may control Ghostty. Allow it; you can change it later in System Settings ▸ Privacy & Security ▸ Automation.

## Using it from Claude Code
Sessions that Foreman starts already know their feature. A SessionStart hook briefs them, and the tools default to that feature. In any other session in a tracked repo you can say things like *"file a Foreman feature for the flaky export test"* or *"what's in review?"*.

| tool | what it does |
|---|---|
| `list_projects` / `add_project` | the tracked repos |
| `list_features` | filter by project and status |
| `get_feature` | spec, acceptance criteria, definition of done, notes, runs |
| `create_feature` | file new work (as idea or ready) |
| `update_feature` | status, spec, branch, `pr_url`, priority, plus an optional note |
| `add_note` | progress, questions, notes |

See `docs/mcp.md` for details.

## Data
`~/Library/Application Support/Foreman/foreman.db` (SQLite, WAL). Override it with `FOREMAN_DB`.

## Development
See `CLAUDE.md`. Quick version:
```
cd Packages/ForemanKit && swift test --scratch-path .build/main
xcodegen generate && xcodebuild -project Foreman.xcodeproj -scheme Foreman -destination 'platform=macOS' -derivedDataPath .build/xcode-main test
```
