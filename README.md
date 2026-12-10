# Foreman

A small Mac app for tracking feature work across your repos, which also starts Claude Code sessions to build those features.

- **Track** features per project (a git repo). Each feature has a markdown spec, acceptance criteria, a priority and a status: idea → ready → in progress → review → done (or dropped).
- **Execute** opens a Ghostty tab in the repo and runs `claude --dangerously-skip-permissions`. Claude gets a short prompt that points it at the feature. If the project uses worktrees, it also passes `--worktree feat-<id>-<slug>`.
- **Bulk Execute**: select several features (or choose *Execute all Ready*). Foreman opens one Ghostty window with a tab per feature. Each project has a cap on parallel sessions (`max parallel`); features over the cap wait in a queue and start as slots free up.
- **Questions**: when a session asks one, you get a notification and the feature appears under *Needs You*. *Answer* on the question types your reply into the session (tmux sessions; for Ghostty tabs or ended sessions it is saved on the feature and Foreman says so).
- **Definition of done** is set per project:
  - **Pull request opened** (default): a feature can't enter *review* without a PR URL, and becomes *done* when Foreman sees the PR merged (via `gh`).
  - **Committed on a branch**.
  - **Manual**.

  A feature can add its own acceptance criteria. Sessions are told the contract, and the MCP server enforces it.
- **Workflow steps** (Project Settings): skills or slash commands sessions must run before starting, before review, or after review feedback. A session logs each with a `Step done: <step>` progress note, and the feature shows them as a checklist, where you can skip steps or add its own. A project can require the before-review steps for *review*, or instead disable all skills and commands (`--disable-slash-commands`) for bare sessions.
- **Clean up worktrees** of done or dropped features: *Clean Up Worktree* on a feature, or *Clean Up Closed Worktrees…* on a project (it lists what it will remove and what it keeps, and why). A project can also remove a feature's worktree when its PR merges, and delete the merged local branch. Foreman never forces anything: a worktree with uncommitted changes, or whose session is still open, is kept and the reason shown.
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
**Set up each repo once:** run `/foreman:setup` in a Claude Code session in that repo. It adds the repo as a project if needed. It then reads the repo's CLAUDE.md, CI scripts and PR conventions, and proposes a project-specific definition of done, worktree setting and parallel cap. You confirm before it writes anything. Running Claude Code in the repo also accepts Claude Code's trust dialog there, which `--worktree` sessions need.

Sessions that Foreman starts already know their feature. A SessionStart hook briefs them, and the tools default to that feature. In any other session in a tracked repo you can say things like *"file a Foreman feature for the flaky export test"* or *"what's in review?"*.

| tool | what it does |
|---|---|
| `list_projects` / `add_project` | the tracked repos |
| `get_project` / `update_project` | a project's settings: definition of done, worktrees, parallel cap |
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
