# CLAUDE.md

# Foreman

A local Mac app for tracking feature work across repos. Features live in a SQLite database. **Execute** starts
`claude --dangerously-skip-permissions` on a feature in a detached tmux session (or, if Settings say so, a Ghostty
tab), and bulk Execute starts many at once. **Focus** shows a session in a single Ghostty viewer tab. Claude Code
sessions read and write the same database through the `foreman` plugin's MCP server.

## Layout
- `Packages/ForemanKit`: the headless engine. Run `swift test` here.
  - `ForemanStore`: the GRDB models (`Project`, `Feature`, `Note`, `Run`), migrations, `FeatureStore`,
    `DoneContract` and `ChangeWatcher`. `SessionSettings` + `SettingLayers` hold the per-session settings (model,
    effort, `SubagentPolicy`) and their layering, feature > batch > project > global. Add new per-session settings
    there. `CustomAgents` validates a project's `--agents` JSON. Database: `DatabaseLocation.path()`, which is
    `$FOREMAN_DB` or `~/Library/Application Support/Foreman/foreman.db`.
  - `ForemanLaunch`:
    - `ClaudeCommand` builds the claude command lines. `AgentCatalog` lists the subagent types Foreman knows (built-in,
      custom, `.claude/agents` files), which a `SubagentPolicy.only` denies when it doesn't list them.
    - `TerminalLauncher` implementations: `TmuxLauncher` runs sessions on Foreman's own tmux server (`-L foreman`,
      config `TmuxConfig`) and shows them through one viewer tab; `GhosttyLauncher` drives Ghostty over AppleScript
      (tabs, and the viewer); `RoutingLauncher` sends new sessions to the one Settings pick and everything else by
      terminal id (`foreman-<id>` is tmux, a UUID is Ghostty).
    - `BatchPlanner` decides what a bulk Execute starts, queues or skips.
    - `GitHubCLIStatusChecker` (`PRStatusChecker`) reads PR state, checks rollup, review decision, mergeability and
      base branch through `gh` (counting checks with `GitHubCLIMerger.checks`). `ExecutionCoordinator.refreshPRStates`
      stores them on the feature and notes a transition to failing checks, changes requested or conflicts once
      (`UNKNOWN` mergeability keeps the last known value). With the project's `sendBackOnFailure` / `resolveConflicts`
      it sends the feature back instead, and `deliverAutomaticSendBack` tells its own session (typed into live tmux,
      else resumed), within `maxParallel`: over the cap, the resume waits in the queue (`queuedPrompts`).
    - `GitHubCLIMerger` (`PRMerger`) reads what a merge confirmation shows and runs `gh pr merge`, always with
      `--match-head-commit`. Merging is user-only: the app's Merge sheet calls `ExecutionCoordinator.prepareMerge` /
      `merge`; the MCP server has no merge tool, and must never get one. Its `gh` parsing is tested against
      `Tests/ForemanLaunchTests/Fixtures`.
    - `TranscriptUsageReader` reads each run's tokens, cost and duration from Claude Code's transcripts
      (`~/.claude/projects/*/<session id>.jsonl` plus `<session id>/subagents/`); `ExecutionCoordinator.refreshUsage`
      stores them in `runs.usage`. `ModelPricing` holds the list prices: add new models there. Its `activity`
      (`SessionActivity.swift`) tells from a transcript's last records whether a session is mid-turn, so the Merge
      sheet warns only about a session that may still push, not one idle at its prompt. Both are off unless
      `usageReader` is set, so tests never read the real transcripts.
    - `ExecutionCoordinator` is the app's single entry point for running features (and cleaning up their worktrees).
    - `WorktreeCleaner` (+ `WorktreeGit`) finds and removes closed features' `.claude/worktrees/<name>`, never forced.
      Tests use real worktrees of a temp repo (`TempRepo`), never the user's repos.
  - `ForemanMCPCore` + `foreman-mcp`: the stdio MCP server the plugin runs.
- `App/Sources`: the SwiftUI app (macOS 26). `App/Tests`: Swift Testing (`@testable import Foreman`).
  - Menu bar extra: `MenuBarViews` renders `MenuBarSummary`. While it is on, closing the window doesn't quit
    (`AppDelegate`). Store the `isInserted` value only when it changes, or SwiftUI rebuilds the scenes for ever.
  - `Notifications/`: macOS notifications. `NotificationKind` lists the events (each has a Settings toggle);
    `FeatureStateTracker` finds status/PR changes against a last-seen state kept in `UserDefaults`, and
    `ExecutionCoordinator.onEvent` reports queue starts, queued launch failures and ended sessions. Tests pass a
    recording `FeatureNotifier`; never post real notifications from a test.
- `plugin/`: the Claude Code plugin (MCP server launcher, skill, SessionStart hook). `.claude-plugin/marketplace.json`
  makes this repo a local marketplace for it.
- `project.yml`: XcodeGen. Run `xcodegen generate` after adding or removing app files. The `.xcodeproj` is committed.

## Rules
- **Schema**: every column is snake_case and every Swift property camelCase, mapped with explicit `CodingKeys`.
  Schema changes go in a *new* `DatabaseMigrator` migration, never by editing `v1`.
- **Concurrent writers**: the app and any number of `foreman-mcp` processes write at once. Keep write transactions
  short, and never hold one across `await` or I/O.
- **Status changes**: always go through `FeatureStore.updateFeature`, which writes the status note and enforces
  `DoneContract`. Only the app may pass `enforceContract: false`, and only after the user confirms.
- **Environment of a session Execute starts**:
  - `FOREMAN_FEATURE_ID`: the feature id. MCP tools default their `id` to it.
  - `FOREMAN_SESSION_ID`: the claude `--session-id`. MCP notes are authored `claude:<first 8 chars>`, or `claude`
    without it.
  - `FOREMAN_DB`: the database path.
- **Automation authorship**: the app's own automated writes are authored `foreman`; the user's are `user`.
- **Tests**:
  - Use Swift Testing (`import Testing`), with real assertions, not just "doesn't crash".
  - Use temp-file databases only (`FeatureStore(path:)` on a temp dir); never touch the real database.
  - Never drive the real Ghostty or `gh` in a test: use fakes of `TerminalLauncher` / `PRStatusChecker`. Real tmux
    is fine, only on a throwaway socket (`TmuxSandbox`, killed when the test ends), never `-L foreman`.
- **Builds by several agents at once**: give each agent its own build dir, `swift test --scratch-path .build/<name>`
  and `xcodebuild … -derivedDataPath .build/xcode-<name>`.

## Build / run
```
cd Packages/ForemanKit && swift test --scratch-path .build/main
xcodegen generate && xcodebuild -project Foreman.xcodeproj -scheme Foreman -destination 'platform=macOS' -derivedDataPath .build/xcode-main test
open .build/xcode-main/Build/Products/Debug/Foreman.app
scripts/install.sh   # Release build → /Applications, embeds foreman-mcp in Contents/Helpers, installs the plugin
```
