import Foundation
import ForemanStore

// Phase 0 contract for ForemanLaunch. Agent B implements everything marked TODO(B); the app (agent C) codes against
// these signatures. Signatures may grow (new optional parameters, new members) but existing ones must not break.

// MARK: - What to run

/// One terminal to open: a tab in Ghostty that types `commandLine` into the user's login shell.
public struct LaunchSpec: Sendable, Hashable {
    public var featureId: Int64
    /// Tab title, e.g. `#12 Add dark mode`.
    public var tabTitle: String
    /// Directory the shell starts in (the repo, or the run's worktree for Resume).
    public var workingDirectory: String
    /// The full shell line typed into the terminal (without the trailing newline), every argument quoted.
    public var commandLine: String
    /// Extra environment: `FOREMAN_FEATURE_ID`, `FOREMAN_SESSION_ID` and `FOREMAN_DB`.
    public var environment: [String: String]

    public init(featureId: Int64, tabTitle: String, workingDirectory: String, commandLine: String, environment: [String: String]) {
        self.featureId = featureId
        self.tabTitle = tabTitle
        self.workingDirectory = workingDirectory
        self.commandLine = commandLine
        self.environment = environment
    }
}

/// Builds the `claude` command lines Execute and Resume type into the terminal.
public enum ClaudeCommand {
    /// Environment variable carrying the feature id into the session (read by foreman-mcp and the plugin's hook).
    public static let featureIdKey = "FOREMAN_FEATURE_ID"
    /// Environment variable carrying the claude session id (foreman-mcp authors notes `claude:<first 8 chars>`).
    public static let sessionIdKey = "FOREMAN_SESSION_ID"

    /// `claude --dangerously-skip-permissions --session-id <uuid> -n '<name>' [--worktree <name>] <extra> '<prompt>'`
    /// in `project.repoPath`.
    public static func start(feature: Feature, project: Project, sessionId: UUID, databasePath: String) -> LaunchSpec {
        fatalError("TODO(B)")
    }

    /// `claude --dangerously-skip-permissions --resume <uuid> <extra>` in the run's worktree (if it exists) or its
    /// working directory.
    public static func resume(run: Run, feature: Feature, project: Project, databasePath: String) -> LaunchSpec {
        fatalError("TODO(B)")
    }

    /// The short first prompt: which feature, fetch it with get_feature, log with add_note, the definition of done.
    public static func prompt(feature: Feature, project: Project) -> String {
        fatalError("TODO(B)")
    }

    /// POSIX single-quote quoting for zsh/bash: `it's` → `'it'\''s'`.
    public static func shellQuote(_ value: String) -> String {
        fatalError("TODO(B)")
    }
}

// MARK: - Terminals

public struct LaunchedTerminal: Sendable, Hashable {
    public var featureId: Int64
    /// Ghostty's stable terminal id.
    public var terminalId: String
    public init(featureId: Int64, terminalId: String) {
        self.featureId = featureId
        self.terminalId = terminalId
    }
}

/// Opens and inspects terminals. `GhosttyLauncher` is the real one; tests use fakes.
public protocol TerminalLauncher: Sendable {
    /// Opens one tab per spec, in order. With `newWindow`, the first spec opens a new window and the rest are tabs
    /// in that window; otherwise each opens a tab in the front window (or a new window if there is none).
    /// Returns one result per spec, in order. Throws `LaunchError` if the scripting call fails.
    func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal]
    /// Brings the terminal's window and tab to the front.
    func focus(terminalId: String) async throws
    /// Ids of every terminal currently open in Ghostty (empty if Ghostty isn't running).
    func liveTerminalIds() async throws -> Set<String>
}

public enum LaunchError: Error, Sendable, Equatable, LocalizedError {
    /// AppleScript failed: the message and error number from `NSAppleScript`.
    case script(message: String, code: Int)
    /// macOS refused Apple Events to Ghostty (System Settings ▸ Privacy & Security ▸ Automation).
    case notAuthorized
    case ghosttyNotInstalled

    public var errorDescription: String? {
        switch self {
        case .script(let message, let code): "Ghostty scripting failed (\(code)): \(message)"
        case .notAuthorized: "Foreman isn't allowed to control Ghostty. Allow it in System Settings ▸ Privacy & Security ▸ Automation."
        case .ghosttyNotInstalled: "Ghostty isn't installed."
        }
    }
}

/// Drives Ghostty 1.4+ through its AppleScript dictionary (`Ghostty.sdef`): `new surface configuration`,
/// `new window` / `new tab … with configuration`, `name override`, `focus`, terminal ids.
public final class GhosttyLauncher: TerminalLauncher {
    /// Pause between tabs in one `open` call, so tab creation doesn't race.
    public let spacing: Duration

    public init(spacing: Duration = .milliseconds(300)) {
        self.spacing = spacing
    }

    public func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal] {
        fatalError("TODO(B)")
    }

    public func focus(terminalId: String) async throws {
        fatalError("TODO(B)")
    }

    public func liveTerminalIds() async throws -> Set<String> {
        fatalError("TODO(B)")
    }
}

// MARK: - Pull requests

public protocol PRStatusChecker: Sendable {
    /// The PR's state, via `gh pr view <url> --json state`.
    func state(of prUrl: String) async throws -> PRState
}

/// Runs the `gh` CLI (found on the login shell's PATH).
public struct GitHubCLIStatusChecker: PRStatusChecker {
    public init() {}
    public func state(of prUrl: String) async throws -> PRState {
        fatalError("TODO(B)")
    }
}

// MARK: - Batches

public enum SkipReason: Sendable, Hashable {
    /// Already `in_progress` with a live terminal.
    case alreadyRunning
    /// `done` or `dropped`.
    case closed(FeatureStatus)
    /// Already waiting in the queue.
    case alreadyQueued

    public var description: String {
        switch self {
        case .alreadyRunning: "already running"
        case .closed(let status): "already \(status.title.lowercased())"
        case .alreadyQueued: "already queued"
        }
    }
}

/// What a bulk Execute will do, shown in the confirmation sheet before anything starts.
public struct BatchPlan: Sendable, Hashable {
    /// Start now, in order.
    public var toStart: [Feature]
    /// Wait for a free slot (`Project.maxParallel`), in order.
    public var toQueue: [Feature]
    public var skipped: [Skipped]
    /// Human-readable warnings, e.g. a project with `useWorktree` off running several sessions in one checkout.
    public var warnings: [String]

    public struct Skipped: Sendable, Hashable {
        public var feature: Feature
        public var reason: SkipReason
        public init(feature: Feature, reason: SkipReason) {
            self.feature = feature
            self.reason = reason
        }
    }

    public init(toStart: [Feature] = [], toQueue: [Feature] = [], skipped: [Skipped] = [], warnings: [String] = []) {
        self.toStart = toStart
        self.toQueue = toQueue
        self.skipped = skipped
        self.warnings = warnings
    }

    public var isEmpty: Bool { toStart.isEmpty && toQueue.isEmpty }
}

/// Pure planning: which features start, which queue, which are skipped. No I/O.
public enum BatchPlanner {
    /// - Parameters:
    ///   - features: the selection, in the order the user sees it.
    ///   - projects: by id, for every feature's project.
    ///   - liveCountByProject: live sessions per project right now.
    ///   - liveFeatureIds: features with a live terminal.
    ///   - queuedFeatureIds: features already in the queue.
    public static func plan(
        features: [Feature],
        projects: [Int64: Project],
        liveCountByProject: [Int64: Int],
        liveFeatureIds: Set<Int64>,
        queuedFeatureIds: Set<Int64>
    ) -> BatchPlan {
        fatalError("TODO(B)")
    }
}

// MARK: - Coordinator

/// The app's single entry point for running features: Execute, bulk Execute, Resume, Focus, liveness, the queue and
/// PR state refresh. Owns no UI; the app observes it.
///
/// Execute for one feature: make a session UUID, insert a `Run`, set the status to `in_progress` if it was
/// `idea`/`ready` (author `foreman`), open the tab, store its terminal id on the run.
@MainActor
@Observable
public final class ExecutionCoordinator {
    public let store: FeatureStore
    public let launcher: any TerminalLauncher
    public let prChecker: any PRStatusChecker

    /// Feature ids waiting for a free slot, in start order. In memory only: lost when the app quits.
    public private(set) var queue: [Int64] = []
    /// Terminal ids Ghostty reported at the last `refreshLiveness()`.
    public private(set) var liveTerminalIds: Set<String> = []
    /// The last error from a background refresh, for the UI to show.
    public var lastError: String?

    public init(store: FeatureStore, launcher: any TerminalLauncher, prChecker: any PRStatusChecker) {
        self.store = store
        self.launcher = launcher
        self.prChecker = prChecker
    }

    /// Whether the feature's latest run has a live terminal.
    public func isLive(featureId: Int64) -> Bool {
        fatalError("TODO(B)")
    }

    /// Plans a bulk Execute of `featureIds` (see `BatchPlanner`).
    public func plan(featureIds: [Int64]) throws -> BatchPlan {
        fatalError("TODO(B)")
    }

    /// Starts `plan.toStart` (one new Ghostty window when there are two or more, else a tab) and queues `plan.toQueue`.
    public func execute(_ plan: BatchPlan) async throws {
        fatalError("TODO(B)")
    }

    /// Execute one feature now, ignoring the parallel cap.
    public func execute(featureId: Int64) async throws {
        fatalError("TODO(B)")
    }

    /// Reopens the feature's latest session (`claude --resume`) in a new tab.
    public func resume(featureId: Int64) async throws {
        fatalError("TODO(B)")
    }

    /// Focuses the feature's live terminal.
    public func focus(featureId: Int64) async throws {
        fatalError("TODO(B)")
    }

    public func removeFromQueue(featureId: Int64) {
        queue.removeAll { $0 == featureId }
    }

    /// Asks Ghostty which terminals exist, then starts queued features whose project has a free slot.
    /// A slot frees when a session's terminal closes or its feature reaches `review`.
    public func refreshLiveness() async {
        fatalError("TODO(B)")
    }

    /// For features in `review` with a `prUrl`: records `prState`, moves merged ones to `done`, notes closed ones.
    public func refreshPRStates() async {
        fatalError("TODO(B)")
    }

    /// Calls `refreshLiveness` every `liveness` and `refreshPRStates` every `prs`, until the task is cancelled.
    public func runBackgroundRefresh(liveness: Duration = .seconds(3), prs: Duration = .seconds(300)) async {
        fatalError("TODO(B)")
    }
}
