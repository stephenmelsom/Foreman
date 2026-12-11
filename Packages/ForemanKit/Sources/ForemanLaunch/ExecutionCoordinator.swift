import Foundation
import ForemanStore
import Observation

/// What `ExecutionCoordinator.deliverSendBack` (or `deliverAutomaticSendBack`) did to tell a session it was sent back.
public enum SendBackDelivery: Sendable, Equatable {
    /// Typed into the feature's live tmux session.
    case typed
    /// The session had ended: resumed, starting on the send-back prompt.
    case resumed
    /// Not told: the session runs in a Ghostty tab, which Foreman can't type into.
    case ghosttyTab
    /// Not told: the feature never ran, or a session is starting or queued (it reads the note with `get_feature`).
    case noSession
    /// Automatic send-backs only: the project had no free slot, so the resume waits in the queue.
    case queued
}

/// Why a coordinator action couldn't run.
public enum CoordinatorError: Error, Sendable, Equatable, LocalizedError {
    /// The feature has never been executed, so there's nothing to resume.
    case noRun(featureId: Int64)
    /// The feature has no session to focus (or send to, or read).
    case notLive(featureId: Int64)
    /// The feature already has a live session, or one is starting.
    case alreadyRunning(featureId: Int64)
    /// The feature is `done` or `dropped`: reopen it before executing it.
    case closed(featureId: Int64, status: FeatureStatus)
    /// The project uses worktrees and Claude Code hasn't been trusted in its repo: `claude --worktree` would exit.
    case untrustedWorkspace(path: String)
    /// The feature has no worktree to clean up (it never ran in one, or it is gone).
    case noWorktree(featureId: Int64)

    public var errorDescription: String? {
        switch self {
        case .noRun(let id): "Feature #\(id) has never been executed."
        case .notLive(let id): "Feature #\(id) has no session."
        case .alreadyRunning(let id):
            "Feature #\(id) is already running (or starting). Use Focus to bring its terminal forward."
        case .closed(let id, let status):
            "Feature #\(id) is \(status.title.lowercased()). Move it back to Ready before executing it."
        case .untrustedWorkspace(let path):
            "Claude Code hasn't been trusted in \(path) yet, and --worktree sessions need that. Use the project's \"Trust in Claude Code…\" action (or run claude there once and accept the trust dialog), then Execute again."
        case .noWorktree(let id): "Feature #\(id) has no worktree to clean up."
        }
    }
}

/// Something the coordinator did on its own that the user may want to hear about (the app turns these into
/// notifications). Emitted once, when it happens, through `ExecutionCoordinator.onEvent`.
public enum CoordinatorEvent: Sendable, Equatable {
    /// A queued feature got a free slot and its tab opened.
    case queuedFeatureStarted(featureId: Int64)
    /// A queued feature couldn't start (Ghostty failed, the workspace isn't trusted, or a blocker was dropped). It has
    /// left the queue.
    case launchFailed(featureId: Int64, reason: String)
    /// The feature's session terminal is gone while the feature is still `in_progress` (the run's
    /// `sessionEndedNote` was written). Once per run, even across relaunches.
    case sessionEnded(featureId: Int64)
    /// The feature's PR newly conflicts with its base branch, and the project resolves conflicts automatically: it was
    /// sent back to In Progress and its session told (or queued to be resumed) to rebase and resolve them.
    case conflictSentBack(featureId: Int64)

    public var featureId: Int64 {
        switch self {
        case .queuedFeatureStarted(let id), .launchFailed(let id, _), .sessionEnded(let id), .conflictSentBack(let id): id
        }
    }
}

/// Whether an answer reached the session that asked. It is saved on the feature either way.
public enum AnswerDelivery: Sendable, Equatable {
    /// Typed into the feature's live session.
    case sent
    /// The feature has no live session to type into.
    case noSession
    /// There is a session, but typing into it failed (e.g. a Ghostty tab, which can't be typed into).
    case failed(reason: String)
}

/// The app's single entry point for running features: Execute, bulk Execute, Resume, Focus, liveness, the queue and
/// PR state refresh. Owns no UI; the app observes it.
///
/// Execute for one feature: make a session UUID, insert a `Run`, set the status to `in_progress` if it was
/// `idea`/`ready` (author `foreman`), start the session (a detached tmux session or a Ghostty tab, as the launcher
/// decides), store its terminal id on the run.
@MainActor
@Observable
public final class ExecutionCoordinator {
    /// Author of every write the coordinator makes on its own.
    public static let author = "foreman"
    /// The note written once per run when its terminal disappears while the feature is `in_progress`.
    public static let sessionEndedNote = "Session ended while in progress"
    /// Author of the notes of actions the user took through the coordinator (merging).
    public static let userAuthor = "user"

    public let store: FeatureStore
    public let launcher: any TerminalLauncher
    public let prChecker: any PRStatusChecker
    /// Merges PRs for the app. Nil: merging is unavailable (`MergeError.unavailable`).
    public let merger: (any PRMerger)?
    /// Features whose PR waits on GitHub after a merge from the app (auto-merge, a merge queue, a merge GitHub hasn't
    /// reported yet), checked every `refreshIntervals().merges`. In memory only; the merge confirmation reads the
    /// truth again.
    public private(set) var pendingMerges: [Int64: PendingMerge] = [:]
    /// Features whose merge is running.
    public private(set) var merging: Set<Int64> = []

    /// Feature ids waiting for a free slot, in start order. In memory only: lost when the app quits.
    public private(set) var queue: [Int64] = []
    /// The bulk Execute overrides (model, effort, subagents) of queued features that had any, applied when they start.
    public private(set) var queuedSettings: [Int64: SessionSettings] = [:]
    /// Queued features that wait to *resume* their latest session on this prompt (an automatic send-back), rather
    /// than to start a new one.
    public private(set) var queuedPrompts: [Int64: String] = [:]
    /// The app's global defaults (Settings), read at every start.
    public var globalSettings: @MainActor () -> SessionSettings = { .none }
    /// The agent types found for a repo (`AgentCatalog.discover`), read at every start and resume, so a
    /// `SubagentPolicy.only` denies those it doesn't list. None by default; the app reads the real ones.
    public var discoverAgents: @MainActor (_ repoPath: String) -> [String] = { _ in [] }
    /// How often `runBackgroundRefresh` runs each loop, read at every tick, so a change applies within
    /// `refreshTick` without restarting the refresh. The defaults unless the app reads Settings ▸ Polling.
    public var refreshIntervals: @MainActor () -> RefreshIntervals = { .defaults }
    /// How often a waiting loop checks its interval and `refreshNow` requests.
    @ObservationIgnored var refreshTick: Duration = .seconds(1)
    /// Loops `refreshNow` asked to run at their next tick.
    @ObservationIgnored private var wakeRequests: Set<RefreshLoop> = []
    /// Live terminal ids the launcher reported at the last `refreshLiveness()` (plus the ones opened since).
    public private(set) var liveTerminalIds: Set<String> = []
    /// How ended terminals exited, where the launcher knows (tmux), as of the last `refreshLiveness()`.
    public private(set) var terminalExits: [String: TerminalExit] = [:]
    /// The last error from a background refresh, for the UI to show.
    public var lastError: String?
    /// Every feature's most recent run, as of the last `refreshLiveness()` (plus the ones started since).
    public private(set) var latestRuns: [Int64: Run] = [:]
    /// Features whose Execute or Resume is in progress (run recorded, tab not open yet). They hold their project's
    /// slots, can't be started again, and the queue doesn't drain while any exist. The UI may show "Starting…".
    public private(set) var starting: Set<Int64> = []
    /// Whether a `refreshLiveness()` has succeeded yet. Until then `liveTerminalIds` is only what this coordinator
    /// opened itself, so nothing counts as stalled.
    public private(set) var livenessKnown = false
    /// Whether Claude Code trusts a repo (`ClaudeTrust.isTrusted`); replaceable for tests.
    public var trustCheck: @Sendable (String) -> Bool = { ClaudeTrust.isTrusted($0) }
    /// Reads Claude Code's transcripts: runs' tokens, cost and duration, and whether an open session is in a turn
    /// (the merge confirmation warns only then). Nil (the default): they aren't read.
    @ObservationIgnored public var usageReader: TranscriptUsageReader?
    /// Finds and removes closed features' worktrees; replaceable for tests.
    @ObservationIgnored public var worktreeCleaner = WorktreeCleaner()
    /// Features whose PR merged while a session of theirs was open (or Ghostty couldn't be asked), in a project that
    /// cleans up on merge. Their worktree is cleaned up at the first liveness refresh that finds no session. In memory
    /// only.
    public private(set) var pendingCleanups: Set<Int64> = []
    /// Called on the main actor for every `CoordinatorEvent`, as it happens.
    @ObservationIgnored public var onEvent: ((CoordinatorEvent) -> Void)?
    /// Bumped whenever a launch opens terminals, so a liveness poll that began before can tell it is stale.
    private var launchGeneration = 0

    public init(
        store: FeatureStore, launcher: any TerminalLauncher, prChecker: any PRStatusChecker,
        merger: (any PRMerger)? = nil
    ) {
        self.store = store
        self.launcher = launcher
        self.prChecker = prChecker
        self.merger = merger
        latestRuns = (try? store.latestRuns()) ?? [:]
    }

    // MARK: - Liveness

    /// Whether the feature's latest run has a live terminal.
    public func isLive(featureId: Int64) -> Bool {
        guard let terminal = latestRuns[featureId]?.ghosttyTerminalId else { return false }
        return liveTerminalIds.contains(terminal)
    }

    /// Whether the feature's Execute or Resume is in progress.
    public func isStarting(featureId: Int64) -> Bool { starting.contains(featureId) }

    /// Stalled: the feature is `in_progress` and has a run, but no live terminal, and isn't starting or queued.
    /// Nothing is working on it; Resume (or moving it out of `in_progress`) clears it. Always false before the first
    /// successful liveness poll.
    public func isStalled(_ feature: Feature) -> Bool {
        guard livenessKnown, feature.status == .inProgress, let id = feature.id, latestRuns[id] != nil else {
            return false
        }
        return !isLive(featureId: id) && !starting.contains(id) && !queue.contains(id)
    }

    /// Sessions per project that hold a slot: a live terminal whose feature isn't in `review`, `done` or `dropped`,
    /// plus every feature that is starting.
    func liveCountByProject(features: [Int64: Feature]) -> [Int64: Int] {
        var counts: [Int64: Int] = [:]
        for (featureId, _) in latestRuns where isLive(featureId: featureId) && !starting.contains(featureId) {
            guard let feature = features[featureId], Self.holdsSlot(feature.status) else { continue }
            counts[feature.projectId, default: 0] += 1
        }
        for featureId in starting {
            guard let feature = features[featureId] else { continue }
            counts[feature.projectId, default: 0] += 1
        }
        return counts
    }

    private func allFeatures() throws -> [Int64: Feature] {
        Dictionary(try store.features().map { ($0.id ?? 0, $0) }, uniquingKeysWith: { a, _ in a })
    }

    static func holdsSlot(_ status: FeatureStatus) -> Bool {
        !(status == .review || status.isClosed)
    }

    // MARK: - Planning and executing

    /// Plans a bulk Execute of `featureIds` (see `BatchPlanner`). Ids with no feature are left out.
    public func plan(featureIds: [Int64]) throws -> BatchPlan {
        let all = try allFeatures()
        let projects = Dictionary(try store.projects().map { ($0.id ?? 0, $0) }, uniquingKeysWith: { a, _ in a })
        let live = Set(latestRuns.keys.filter { isLive(featureId: $0) }).union(starting)
        let untrusted = untrustedProjects(projects.values)
        let wanted = featureIds.compactMap { all[$0] }
        var plan = BatchPlanner.plan(
            features: wanted.filter { !untrusted.contains($0.projectId) },
            projects: projects,
            liveCountByProject: liveCountByProject(features: all),
            liveFeatureIds: live,
            queuedFeatureIds: Set(queue),
            graph: try store.dependencyGraph())
        for feature in wanted where untrusted.contains(feature.projectId) {
            plan.skipped.append(.init(feature: feature, reason: .untrustedWorkspace))
        }
        for id in untrusted.sorted() {
            guard let project = projects[id], wanted.contains(where: { $0.projectId == id }) else { continue }
            plan.warnings.append(CoordinatorError.untrustedWorkspace(path: project.repoPath).errorDescription ?? "")
        }
        return plan
    }

    /// Projects whose sessions would use `--worktree` in a repo Claude Code doesn't trust yet.
    private func untrustedProjects(_ projects: some Sequence<Project>) -> Set<Int64> {
        Set(projects.filter { $0.useWorktree && !trustCheck($0.repoPath) }.compactMap(\.id))
    }

    /// Opens a tab running plain `claude` (normal permissions) in the project's repo, so the user can accept
    /// Claude Code's trust dialog there.
    public func openTrustTab(projectId: Int64) async throws {
        guard let project = try store.project(id: projectId) else { throw StoreError.noSuchProject(projectId) }
        let spec = LaunchSpec(
            featureId: 0, tabTitle: ClaudeCommand.sanitize("Trust \(project.name)"),
            workingDirectory: project.repoPath, commandLine: "claude", environment: [:])
        try await launcher.openForUser(spec)
    }

    /// Starts `plan.toStart` (for Ghostty tabs: one new window when there are two or more, else a tab) and queues
    /// `plan.toQueue`.
    /// Features of `toStart` that are live, starting or closed by now are left out.
    ///
    /// - Parameter settings: the batch's overrides, for every feature that doesn't set them itself (queued ones too,
    ///   when they start).
    public func execute(_ plan: BatchPlan, settings: SessionSettings = .none) async throws {
        for feature in plan.toQueue {
            if let id = feature.id, !queue.contains(id), !starting.contains(id), !isLive(featureId: id) {
                queue.append(id)
                if !settings.isEmpty { queuedSettings[id] = settings }
            }
        }
        guard !plan.toStart.isEmpty else { return }
        try await start(plan.toStart, newWindow: plan.toStart.count >= 2, batch: settings)
    }

    /// Execute one feature now, ignoring the parallel cap. A queued feature leaves the queue.
    ///
    /// Throws `CoordinatorError.alreadyRunning` if it is live or starting (so a double click starts it once), and
    /// `CoordinatorError.closed` if it is done or dropped.
    public func execute(featureId: Int64) async throws {
        guard let feature = try store.feature(id: featureId) else { throw StoreError.noSuchFeature(featureId) }
        try checkCanStart(feature)
        removeFromQueue(featureId: featureId)
        try await start([feature], newWindow: false)
    }

    private func checkCanStart(_ feature: Feature) throws {
        let id = feature.id ?? 0
        if starting.contains(id) || isLive(featureId: id) { throw CoordinatorError.alreadyRunning(featureId: id) }
        if feature.status.isClosed { throw CoordinatorError.closed(featureId: id, status: feature.status) }
        if let project = try store.project(id: feature.projectId), project.useWorktree, !trustCheck(project.repoPath) {
            throw CoordinatorError.untrustedWorkspace(path: project.repoPath)
        }
    }

    /// Inserts a run per feature, marks idea/ready ones in progress, opens their tabs in one launcher call and stores
    /// the terminal ids. On failure, notes the failure on every feature whose tab didn't open and rethrows.
    /// Features that are live, starting or closed (as stored now) are skipped. The rest are `starting` until the
    /// launcher returns.
    @discardableResult
    private func start(
        _ features: [Feature], newWindow: Bool, batch: SessionSettings = .none
    ) async throws -> Set<Int64> {
        // The plan may be a moment old: use the stored status and title.
        var fresh: [Feature] = []
        for planned in features {
            guard let id = planned.id, !starting.contains(id), !isLive(featureId: id),
                let feature = try store.feature(id: id), !feature.status.isClosed
            else { continue }
            fresh.append(feature)
        }
        guard !fresh.isEmpty else { return [] }
        // Claimed before the first suspension, so nothing else can start these meanwhile.
        let ids = Set(fresh.compactMap(\.id))
        starting.formUnion(ids)
        defer { starting.subtract(ids) }

        var specs: [LaunchSpec] = []
        var runs: [Int64: Run] = [:]
        let global = globalSettings()
        for feature in fresh {
            let id = feature.id ?? 0
            guard let project = try store.project(id: feature.projectId) else {
                throw StoreError.noSuchProject(feature.projectId)
            }
            // A re-executed feature keeps its first worktree, even if its title (and so its slug) changed since.
            let worktree = project.useWorktree ? try previousWorktreeName(featureId: id) ?? feature.worktreeName : nil
            let spec = ClaudeCommand.start(
                feature: feature, project: project, sessionId: UUID(), databasePath: store.path, worktreeName: worktree,
                batch: batch, global: global, discoveredAgents: discoverAgents(project.repoPath))
            let run = try store.addRun(
                Run(
                    featureId: id,
                    sessionId: spec.environment[ClaudeCommand.sessionIdKey] ?? "",
                    worktreeName: worktree,
                    workingDirectory: project.repoPath,
                    model: spec.settings.model,
                    effort: spec.settings.effort,
                    subagents: spec.settings.subagents))
            if feature.status == .idea || feature.status == .ready {
                try store.updateFeature(id: id, FeatureChange(status: .inProgress), author: Self.author)
            }
            specs.append(spec)
            runs[id] = run
            latestRuns[id] = run
        }
        return try await launch(specs, newWindow: newWindow, runs: runs, action: "Execute")
    }

    /// The worktree name of the feature's most recent run that had one.
    private func previousWorktreeName(featureId: Int64) throws -> String? {
        try store.runs(featureId: featureId).last { !($0.worktreeName ?? "").isEmpty }?.worktreeName
    }

    /// Opens `specs`, records the terminal ids on `runs`, notes failures. Returns the features whose tab opened.
    @discardableResult
    private func launch(
        _ specs: [LaunchSpec], newWindow: Bool, runs: [Int64: Run], action: String
    ) async throws -> Set<Int64> {
        let launched: [LaunchedTerminal]
        var failure: (any Error)?
        do {
            launched = try await launcher.open(specs, newWindow: newWindow)
        } catch let partial as PartialLaunchFailure {
            launched = partial.launched
            failure = partial.error
        } catch {
            launched = []
            failure = error
        }
        var opened: Set<Int64> = []
        if !launched.isEmpty { launchGeneration += 1 }
        for terminal in launched {
            guard var run = runs[terminal.featureId], let runId = run.id else { continue }
            try store.setTerminalId(runId: runId, terminalId: terminal.terminalId)
            run.ghosttyTerminalId = terminal.terminalId
            latestRuns[terminal.featureId] = run
            liveTerminalIds.insert(terminal.terminalId)
            opened.insert(terminal.featureId)
        }
        guard let failure else { return opened }
        let reason = failure.localizedDescription
        for spec in specs where !opened.contains(spec.featureId) {
            _ = try? store.addNote(
                featureId: spec.featureId, author: Self.author, kind: .note,
                body: "\(action) failed: Foreman couldn't start the session. \(reason)")
        }
        throw failure
    }

    /// Reopens the feature's latest session (`claude --resume`) in a new tab, recorded as a new run with the same
    /// session id and model. Throws `CoordinatorError.alreadyRunning` if the feature is live or starting.
    /// With a `prompt`, the resumed session starts on it.
    public func resume(featureId: Int64, prompt: String? = nil) async throws {
        guard let detail = try store.detail(featureId: featureId) else { throw StoreError.noSuchFeature(featureId) }
        guard let last = detail.runs.last else { throw CoordinatorError.noRun(featureId: featureId) }
        if starting.contains(featureId) || isLive(featureId: featureId) {
            throw CoordinatorError.alreadyRunning(featureId: featureId)
        }
        starting.insert(featureId)
        defer { starting.remove(featureId) }
        let spec = ClaudeCommand.resume(
            run: last, feature: detail.feature, project: detail.project, databasePath: store.path,
            discoveredAgents: discoverAgents(detail.project.repoPath), prompt: prompt)
        let run = try store.addRun(
            Run(featureId: featureId, sessionId: last.sessionId, worktreeName: last.worktreeName,
                workingDirectory: spec.workingDirectory, model: spec.settings.model, effort: spec.settings.effort,
                subagents: spec.settings.subagents))
        latestRuns[featureId] = run
        try await launch([spec], newWindow: false, runs: [featureId: run], action: "Resume")
    }

    /// Tells the feature's session it was sent back from review with `note` (`ClaudeCommand.sendBackPrompt`), so it
    /// gets on with the changes. Call it after the status change, which records the note.
    ///
    /// Liveness is checked afresh first. A live tmux session has the prompt typed in; an ended one is resumed on it.
    /// A live Ghostty tab can't be typed into, and a feature that never ran (or is starting or queued) has no session
    /// to tell: those are only reported, and the note waits in `get_feature`.
    public func deliverSendBack(featureId: Int64, note: String) async throws -> SendBackDelivery {
        guard let detail = try store.detail(featureId: featureId) else { throw StoreError.noSuchFeature(featureId) }
        let prompt = ClaudeCommand.sendBackPrompt(feature: detail.feature, project: detail.project, note: note)
        await refreshLiveness()
        if isLive(featureId: featureId) {
            guard supportsSessionIO(featureId: featureId) else { return .ghosttyTab }
            try await send(text: prompt, featureId: featureId)
            return .typed
        }
        guard !detail.runs.isEmpty, !starting.contains(featureId), !queue.contains(featureId) else {
            return .noSession
        }
        try await resume(featureId: featureId, prompt: prompt)
        return .resumed
    }

    /// `deliverSendBack` for a send-back Foreman made on its own (a PR that turned conflicting, or failing with
    /// `sendBackOnFailure`), which respects the project's `maxParallel`: an ended session is resumed only if the
    /// project has a free slot, else it is queued and resumed on the prompt when one frees (`drainQueue`). A live
    /// Ghostty tab that can't be told gets a note saying so. It doesn't throw: a failure is reported as `launchFailed`
    /// and kept in `lastError` (a failed resume also notes it, as `resume` does).
    @discardableResult
    public func deliverAutomaticSendBack(featureId: Int64, note: String) async -> SendBackDelivery {
        do {
            guard let detail = try store.detail(featureId: featureId) else { throw StoreError.noSuchFeature(featureId) }
            let prompt = ClaudeCommand.sendBackPrompt(feature: detail.feature, project: detail.project, note: note)
            await refreshLiveness()
            if isLive(featureId: featureId) {
                guard supportsSessionIO(featureId: featureId) else {
                    try store.addNote(
                        featureId: featureId, author: Self.author, kind: .note,
                        body: "Foreman couldn't tell the session about this: it runs in a Ghostty tab. Tell it there.")
                    return .ghosttyTab
                }
                try await send(text: prompt, featureId: featureId)
                return .typed
            }
            guard !detail.runs.isEmpty, !starting.contains(featureId), !queue.contains(featureId) else {
                return .noSession
            }
            let cap = max(1, detail.project.maxParallel)
            let waiting = try queue.contains { try store.feature(id: $0)?.projectId == detail.project.id }
            let live = liveCountByProject(features: try allFeatures())[detail.feature.projectId, default: 0]
            guard !waiting, live < cap else {
                queue.append(featureId)
                queuedPrompts[featureId] = prompt
                return .queued
            }
            try await resume(featureId: featureId, prompt: prompt)
            return .resumed
        } catch {
            let reason = error.localizedDescription
            lastError = "#\(featureId): \(reason)"
            onEvent?(.launchFailed(featureId: featureId, reason: reason))
            return .noSession
        }
    }

    /// Focuses the feature's live terminal.
    public func focus(featureId: Int64) async throws {
        try await launcher.focus(terminalId: try terminalId(featureId: featureId))
    }

    /// Types `text` into the feature's session and presses Return (tmux sessions only).
    public func send(text: String, featureId: Int64) async throws {
        try await launcher.send(text: text, to: try terminalId(featureId: featureId))
    }

    /// Saves `text` as the user's reply to question note `questionId`, then types it into the feature's live session.
    ///
    /// Typing it (rather than having sessions poll for replies) reaches a session that is waiting at its prompt at
    /// once, costs no tokens and doesn't depend on the model remembering to look. A session that is busy queues it.
    /// Only tmux sessions can be typed into.
    ///
    /// Throws only if the reply couldn't be saved; delivery problems are in the result.
    @discardableResult
    public func answer(questionId: Int64, featureId: Int64, text: String) async throws -> AnswerDelivery {
        let question = try store.notes(featureId: featureId).first { $0.id == questionId && $0.kind == .question }
        guard let question else { throw StoreError.noSuchQuestion(questionId) }
        try store.answerQuestion(noteId: questionId, author: Self.userAuthor, body: text)
        guard let terminal = try store.runs(featureId: featureId).last?.ghosttyTerminalId else { return .noSession }
        do {
            // Asked now: the last poll may be seconds old, and a dead tmux pane would swallow the text.
            guard try await launcher.poll(candidates: [terminal]).live.contains(terminal) else { return .noSession }
            try await launcher.send(
                text: Self.answerMessage(featureId: featureId, question: question.body, answer: text), to: terminal)
        } catch {
            return .failed(reason: error.localizedDescription)
        }
        return .sent
    }

    /// What is typed into the session: which question (its first line, shortened), then the answer. Control
    /// characters other than newlines and tabs are dropped, so none acts as a key press. It never starts with `/` or
    /// `!`, which claude would take as a command.
    nonisolated static func answerMessage(featureId: Int64, question: String, answer: String) -> String {
        func clean(_ text: String) -> String {
            let kept = text.replacing("\r\n", with: "\n").unicodeScalars.filter {
                $0 == "\n" || $0 == "\t" || $0.properties.generalCategory != .control
            }
            return String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var excerpt = clean(question).split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if excerpt.count > 120 { excerpt = excerpt.prefix(120) + "…" }
        return "Answer to your question on Foreman feature #\(featureId) (\"\(excerpt)\"): \(clean(answer))"
    }

    /// The last `lines` lines of the feature's session (tmux sessions only; for an ended one, its last screen, while
    /// tmux keeps it).
    public func recentOutput(featureId: Int64, lines: Int) async throws -> String {
        try await launcher.recentOutput(terminalId: try terminalId(featureId: featureId), lines: lines)
    }

    /// Whether the feature's latest session can be read and written to (it runs in tmux).
    public func supportsSessionIO(featureId: Int64) -> Bool {
        latestRuns[featureId]?.ghosttyTerminalId.map(TmuxLauncher.isSessionId) ?? false
    }

    /// The terminal id of the feature's latest run.
    private func terminalId(featureId: Int64) throws -> String {
        let run = try latestRuns[featureId] ?? store.runs(featureId: featureId).last
        guard let terminal = run?.ghosttyTerminalId else { throw CoordinatorError.notLive(featureId: featureId) }
        return terminal
    }

    public func removeFromQueue(featureId: Int64) {
        queue.removeAll { $0 == featureId }
        queuedSettings[featureId] = nil
        queuedPrompts[featureId] = nil
    }

    // MARK: - Refresh

    /// Reads the transcripts that changed since the last time and stores what each run used. The files are read off
    /// the main actor, outside any database transaction.
    public func refreshUsage() async {
        guard let usageReader else { return }
        do {
            let runs = try store.allRuns()
            let updates = await Task.detached(priority: .utility) { usageReader.updates(for: runs) }.value
            for (runId, usage) in updates.sorted(by: { $0.key < $1.key }) {
                try store.setUsage(runId: runId, usage)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Asks the launcher which of the latest runs' terminals are live, closes the tmux sessions of closed features
    /// (`closeFinishedSessions`), then starts queued features whose project has a free slot. A slot frees when a
    /// session ends (its tab closes, or its claude exits) or its feature reaches `review`.
    public func refreshLiveness() async {
        do {
            let generation = launchGeneration
            let candidates = Set(try store.latestRuns().values.compactMap(\.ghosttyTerminalId))
            let poll = try await launcher.poll(candidates: candidates)
            // A launch finished while the launcher was answering: its new terminals may be missing from the poll.
            // Keep them (closed ones drop out at the next poll) rather than under-count the live sessions.
            if generation == launchGeneration { liveTerminalIds = poll.live } else { liveTerminalIds.formUnion(poll.live) }
            terminalExits = poll.exits.filter { !liveTerminalIds.contains($0.key) }
            latestRuns = try store.latestRuns()
            livenessKnown = true
        } catch {
            lastError = error.localizedDescription
            return
        }
        await closeFinishedSessions()
        recordEndedRuns()
        await drainQueue()
        await runPendingCleanups()
    }

    /// Kills the tmux sessions of `done` and `dropped` features, so they don't pile up on the server or keep a merged
    /// feature's worktree: a dead one (its claude exited) at once, a live one once its transcript shows claude idle at
    /// its prompt. One still in a turn, or whose transcript can't be read (or with no `usageReader`), waits for a
    /// later poll. Ghostty tabs are left alone. Runs before `recordEndedRuns`, which then ends the killed runs.
    private func closeFinishedSessions() async {
        let candidates = latestRuns.filter { _, run in
            guard let terminal = run.ghosttyTerminalId, TmuxLauncher.isSessionId(terminal) else { return false }
            return liveTerminalIds.contains(terminal) || terminalExits[terminal] != nil
        }
        guard !candidates.isEmpty else { return }
        for (featureId, run) in candidates.sorted(by: { $0.key < $1.key }) {
            guard let terminal = run.ghosttyTerminalId, let status = closedStatus(featureId) else { continue }
            let live = liveTerminalIds.contains(terminal)
            if live {
                guard let usageReader else { continue }
                let sessionId = run.sessionId
                let activity = await Task.detached(priority: .utility) { usageReader.activity(sessionId: sessionId) }.value
                // The feature may have been reopened or run again while the transcript was read.
                guard activity == .idle, closedStatus(featureId) == status,
                    latestRuns[featureId]?.ghosttyTerminalId == terminal
                else { continue }
            }
            do {
                try await launcher.close(terminalId: terminal)
            } catch {
                // Retried at the next poll.
                lastError = "#\(featureId): \(error.localizedDescription)"
                continue
            }
            guard live else { continue }
            liveTerminalIds.remove(terminal)
            _ = try? store.addNote(
                featureId: featureId, author: Self.author, kind: .note,
                body: "Closed its session: the feature is \(status.title.lowercased()) and claude was idle at its prompt.")
        }
    }

    /// The feature's status if it is `done` or `dropped` and nothing is starting it or waiting to tell its session
    /// something.
    private func closedStatus(_ featureId: Int64) -> FeatureStatus? {
        guard !starting.contains(featureId), !queue.contains(featureId), queuedPrompts[featureId] == nil,
            let status = try? store.feature(id: featureId)?.status, status.isClosed
        else { return nil }
        return status
    }

    /// Marks every latest run whose terminal opened and is gone now as ended (`FeatureStore.endRun`), which notes
    /// `sessionEndedNote` on features still `in_progress`. When the launcher knows how claude exited (tmux), that note
    /// says so, and a feature in any other status gets a `Session ended: …` note with it. The store only does this
    /// once per run, so later polls (or a restarted app) write nothing more. Each in-progress note is also reported
    /// as `CoordinatorEvent.sessionEnded`.
    private func recordEndedRuns() {
        for (featureId, run) in latestRuns.sorted(by: { $0.key < $1.key }) {
            guard let runId = run.id, run.endedAt == nil, let terminal = run.ghosttyTerminalId,
                !liveTerminalIds.contains(terminal), !starting.contains(featureId)
            else { continue }
            let now = Date()
            let exit = terminalExits[terminal]
            do {
                let note = try store.endRun(
                    runId: runId, at: now, author: Self.author,
                    noteIfInProgress: exit.map { "\(Self.sessionEndedNote) (\($0.summary))." } ?? Self.sessionEndedNote,
                    otherwise: exit.map { "Session ended: \($0.summary)." })
                latestRuns[featureId]?.endedAt = now
                if let note, note.body.hasPrefix(Self.sessionEndedNote) { onEvent?(.sessionEnded(featureId: featureId)) }
            } catch {
                // Retried at the next poll.
                lastError = "#\(featureId): \(error.localizedDescription)"
            }
        }
    }

    /// Starts queued features, in order, while their project has a free slot. Does nothing while any launch is in
    /// progress. Each one is re-read just before it starts: one that left the queue meanwhile is skipped, and one
    /// that is gone, closed, in review, live or starting is dropped from the queue.
    ///
    /// A feature with a blocker that isn't done stays queued, without taking a slot, and starts on the first drain
    /// after its last blocker is done. One whose blocker was dropped leaves the queue (`launchFailed`). Automatic
    /// send-backs (`queuedPrompts`) resume work already under way, so dependencies don't hold them.
    private func drainQueue() async {
        guard !queue.isEmpty, starting.isEmpty else { return }
        do {
            let projects = Dictionary(try store.projects().map { ($0.id ?? 0, $0) }, uniquingKeysWith: { a, _ in a })
            let graph = try store.dependencyGraph()
            for featureId in queue {
                // Another Execute may have started while the previous one launched.
                guard starting.isEmpty else { return }
                guard queue.contains(featureId) else { continue }
                guard let feature = try store.feature(id: featureId), !feature.status.isClosed,
                    feature.status != .review, !isLive(featureId: featureId)
                else {
                    removeFromQueue(featureId: featureId)
                    continue
                }
                if queuedPrompts[featureId] == nil {
                    let dropped = graph.droppedBlockers(of: featureId)
                    if !dropped.isEmpty {
                        removeFromQueue(featureId: featureId)
                        let reason = "It is blocked by \(BatchPlan.list(dropped)), which "
                            + (dropped.count == 1 ? "was" : "were") + " dropped."
                        onEvent?(.launchFailed(featureId: featureId, reason: reason))
                        continue
                    }
                    if !graph.openBlockers(of: featureId).isEmpty { continue }
                }
                if let project = projects[feature.projectId], project.useWorktree, !trustCheck(project.repoPath) {
                    removeFromQueue(featureId: featureId)
                    let reason = CoordinatorError.untrustedWorkspace(path: project.repoPath).errorDescription ?? ""
                    lastError = reason
                    onEvent?(.launchFailed(featureId: featureId, reason: reason))
                    continue
                }
                let cap = max(1, projects[feature.projectId]?.maxParallel ?? 1)
                guard liveCountByProject(features: try allFeatures())[feature.projectId, default: 0] < cap else {
                    continue
                }
                // Leave the queue before starting, so a failed launch isn't retried (and noted) every refresh.
                let batch = queuedSettings[featureId] ?? .none
                let prompt = queuedPrompts[featureId]
                removeFromQueue(featureId: featureId)
                do {
                    if let prompt {
                        // An automatic send-back: its own session picks up where it left off.
                        try await resume(featureId: featureId, prompt: prompt)
                        if isLive(featureId: featureId) { onEvent?(.queuedFeatureStarted(featureId: featureId)) }
                    } else if try await start([feature], newWindow: false, batch: batch).contains(featureId) {
                        onEvent?(.queuedFeatureStarted(featureId: featureId))
                    }
                } catch {
                    onEvent?(.launchFailed(featureId: featureId, reason: error.localizedDescription))
                    throw error
                }
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// For features in `review` with a `prUrl`: records the PR's state, checks rollup, review decision and whether it
    /// conflicts with its base, moves merged ones to `done` and notes closed ones.
    ///
    /// Features in `in_progress` with a `prUrl` (sent back for changes, or a session that pushed again without setting
    /// `review`) are checked too, but only for a merge (to `done`) or a close (noted): an open PR there writes nothing,
    /// so its checks and review are recorded, and their transitions noted, once it is back in review.
    ///
    /// When an open PR's checks turn failing, or a reviewer requests changes, it writes one `foreman` note naming the
    /// failing checks, or, if the project has `sendBackOnFailure`, sends the feature back to In Progress with that as
    /// the reason. Likewise when it turns conflicting, sent back if the project has `resolveConflicts`. Only a
    /// transition does that: a poll that finds the same state writes nothing. GitHub's `UNKNOWN` mergeability keeps
    /// what was known, so it is never a transition. A feature sent back keeps its conflict state while in progress, so
    /// returning to review still conflicting doesn't send it back again.
    ///
    /// Each send-back's session is told after all the PRs are checked (`deliverAutomaticSendBack`, in feature order,
    /// within the project's `maxParallel`).
    ///
    /// `gh` is slow, so every write is guarded: it only happens if the feature is still in review with the PR URL and
    /// PR fields that were checked. A feature that changed meanwhile is skipped silently.
    public func refreshPRStates() async {
        let watched: [Feature]
        do {
            watched = try store.features(statuses: [.review, .inProgress])
        } catch {
            lastError = error.localizedDescription
            return
        }
        let inReview = Set(watched.filter { $0.status == .review }.compactMap(\.id))
        pendingMerges = pendingMerges.filter { inReview.contains($0.key) }
        var sentBack: [AutomaticSendBack] = []
        for feature in watched {
            if let sendBack = await refreshPRState(of: feature) { sentBack.append(sendBack) }
        }
        for sendBack in sentBack.sorted(by: { $0.featureId < $1.featureId }) {
            await deliver(sendBack)
        }
    }

    /// A feature `refreshPRState(of:)` sent back to In Progress, whose session is still to be told.
    private struct AutomaticSendBack {
        var featureId: Int64
        /// The reason, as noted (without the "changes requested: " prefix).
        var note: String
        /// Whether the PR newly conflicted (and the project resolves conflicts).
        var conflicts: Bool
    }

    private func deliver(_ sendBack: AutomaticSendBack) async {
        let delivery = await deliverAutomaticSendBack(featureId: sendBack.featureId, note: sendBack.note)
        if sendBack.conflicts, delivery != .noSession {
            onEvent?(.conflictSentBack(featureId: sendBack.featureId))
        }
    }

    /// `refreshPRStates` for one feature, now (after a merge from the app, rather than at the next poll). Does nothing
    /// unless it is in `review` with a `prUrl`.
    public func refreshPRState(featureId: Int64) async {
        do {
            guard let feature = try store.feature(id: featureId) else { return }
            guard feature.status == .review else {
                pendingMerges[featureId] = nil
                return
            }
            if let sendBack = await refreshPRState(of: feature) { await deliver(sendBack) }
        } catch {
            lastError = "#\(featureId): \(error.localizedDescription)"
        }
    }

    /// Returns the send-back it made, if any, for the caller to deliver.
    private func refreshPRState(of feature: Feature) async -> AutomaticSendBack? {
        guard let id = feature.id, let checked = feature.prUrl else { return nil }
        let url = checked.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return nil }
        let seenStatus = feature.status
        let seenState = feature.prState
        let seenSignals = feature.prSignals
        let unchanged: @Sendable (Feature) -> Bool = {
            $0.status == seenStatus && $0.prUrl == checked && $0.prState == seenState && $0.prSignals == seenSignals
        }
        do {
            var status = try await prChecker.status(of: url)
            if status.state != .open { pendingMerges[id] = nil }
            // GitHub hasn't worked out mergeability (yet): keep what was known.
            if status.signals.conflicting == nil { status.signals.conflicting = seenSignals.conflicting }
            guard status.state != seenState || status.signals != seenSignals else { return nil }
            // In progress, only a merge or a close is news: the session is still working on an open PR.
            guard seenStatus == .review || status.state != .open else { return nil }
            switch status.state {
            case .merged:
                do {
                    try store.updateFeature(
                        id: id,
                        FeatureChange(
                            status: .done, prState: .merged, prSignals: status.signals, statusNote: "pull request merged"),
                        author: Self.author, onlyIf: unchanged)
                    await cleanUpAfterMerge(featureId: id)
                } catch let violation as DoneContractViolation {
                    // The project's contract wants more than a PR (e.g. a branch): record the state only.
                    try store.updateFeature(
                        id: id, FeatureChange(prState: .merged, prSignals: status.signals), author: Self.author,
                        onlyIf: unchanged)
                    lastError = "#\(id) was merged but can't move to Done: \(violation.localizedDescription)"
                }
            case .closed:
                try store.updateFeature(
                    id: id,
                    FeatureChange(
                        prState: .closed, prSignals: status.signals,
                        statusNote: seenState == .closed ? nil : "The pull request was closed without merging: \(url)"),
                    author: Self.author, onlyIf: unchanged)
            case .open:
                var change = FeatureChange(prState: .open, prSignals: status.signals)
                let project = try store.project(id: feature.projectId)
                let review = Self.reviewProblem(was: seenSignals, now: status)
                let conflictBase = Self.newConflict(was: seenSignals, now: status)
                let resolves = conflictBase != nil && project?.resolveConflicts == true
                let sendsBack = resolves || (review != nil && project?.sendBackOnFailure == true)
                // A send-back's reason is what the session should do; a note says what happened.
                let conflict = conflictBase.map {
                    sendsBack ? MergeFailure.conflictsNote(base: $0) : "the pull request conflicts with \($0)"
                }
                let problem = [conflict, review].compactMap { $0 }.joined(separator: "; ")
                if sendsBack {
                    change.status = .inProgress
                    change.statusNote = "changes requested: \(problem)"
                } else if !problem.isEmpty {
                    change.statusNote = "\(problem) (\(url))"
                }
                try store.updateFeature(id: id, change, author: Self.author, onlyIf: unchanged)
                if sendsBack {
                    return AutomaticSendBack(featureId: id, note: problem, conflicts: resolves)
                }
            }
        } catch StoreError.precondition {
            // Changed since it was read (moved out of review, a new PR URL, or another refresh wrote first): the next
            // refresh sees the new state.
            return nil
        } catch {
            lastError = "#\(id): \(error.localizedDescription)"
        }
        return nil
    }

    /// The base branch's name when the PR newly conflicts with it. Nil otherwise, including while mergeability is
    /// unknown.
    nonisolated static func newConflict(was old: PRSignals, now status: PRStatus) -> String? {
        guard status.signals.conflicting == true, old.conflicting != true else { return nil }
        return status.baseBranch ?? "the base branch"
    }

    /// What newly went wrong on an open PR, for a note (or a Send Back reason): checks that turned failing (named), and
    /// a review that turned to changes requested. Nil when neither transition happened.
    nonisolated static func reviewProblem(was old: PRSignals, now status: PRStatus) -> String? {
        var parts: [String] = []
        if status.signals.checks == .failing, old.checks != .failing {
            parts.append(
                status.failingChecks.isEmpty
                    ? "CI checks failing" : "CI checks failing: \(status.failingChecks.joined(separator: ", "))")
        }
        if status.signals.reviewDecision == .changesRequested, old.reviewDecision != .changesRequested {
            parts.append("a reviewer requested changes")
        }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    /// Checks the PRs waiting on GitHub after a merge from the app (`pendingMerges`), so they reach `done` soon after
    /// GitHub merges them rather than at the next full poll.
    public func refreshPendingMerges() async {
        for featureId in pendingMerges.keys.sorted() {
            await refreshPRState(featureId: featureId)
        }
    }

    // MARK: - Merging

    /// Reads what the merge confirmation shows: the PR's state, checks, reviews and head, what the repo allows, the
    /// project's defaults and whether a session may still push (`sessionMayPush`). Only for a feature in `review` with
    /// a `prUrl`.
    /// A PR that turns out merged or closed already is recorded straight away (merged: the feature moves to `done`).
    public func prepareMerge(featureId: Int64) async throws -> MergePreparation {
        guard let merger else { throw MergeError.unavailable }
        guard let feature = try store.feature(id: featureId) else { throw StoreError.noSuchFeature(featureId) }
        guard feature.status == .review else { throw MergeError.notInReview(featureId: featureId) }
        let url = (feature.prUrl ?? "").trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { throw MergeError.noPullRequest(featureId: featureId) }
        guard let project = try store.project(id: feature.projectId) else {
            throw StoreError.noSuchProject(feature.projectId)
        }
        async let status = merger.mergeStatus(of: url)
        async let repoSettings = try? merger.repoMergeSettings(.pullRequest(url: url))
        let pr = try await status
        let repo = await repoSettings ?? .unknown
        if pr.state != .open {
            await refreshPRState(featureId: featureId)
        } else if pr.isInMergeQueue {
            pendingMerges[featureId] = .queued
        } else if let auto = pr.autoMerge {
            pendingMerges[featureId] = .autoMerge(auto.method)
        } else {
            pendingMerges[featureId] = nil
        }
        let busy = await sessionMayPush(featureId: featureId)
        return MergePreparation(
            featureId: featureId, featureTitle: feature.title, prUrl: url, status: pr, repo: repo,
            defaultMethod: repo.method(preferring: project.mergeMethod),
            deleteBranchByDefault: project.mergeDeletesBranch,
            liveSessionRunId: busy ? (latestRuns[featureId]?.id ?? 0) : nil)
    }

    /// Whether the feature's session could still push: it is starting, has a prompt queued, or is open and not idle
    /// at its prompt. An open session whose transcript can't be read counts as busy.
    private func sessionMayPush(featureId: Int64) async -> Bool {
        if starting.contains(featureId) || queuedPrompts[featureId] != nil { return true }
        guard isLive(featureId: featureId) else { return false }
        guard let usageReader, let sessionId = latestRuns[featureId]?.sessionId else { return true }
        let activity = await Task.detached(priority: .userInitiated) { usageReader.activity(sessionId: sessionId) }.value
        return activity != .idle
    }

    /// Merges the PR the user confirmed (`gh pr merge … --match-head-commit <the head they saw>`), notes it (author
    /// `user`), and, when it merged, refreshes the PR state at once so the feature moves to `done` through the usual
    /// path and its `DoneContract`. Auto-merge and merge-queue outcomes wait in `pendingMerges`.
    ///
    /// Throws `MergeFailure` with `gh`'s reason (head moved, conflicts, checks, permissions…), and `MergeError` if the
    /// feature left review or got another PR since the confirmation was prepared.
    @discardableResult
    public func merge(_ preparation: MergePreparation, options: MergeOptions) async throws -> MergeOutcome {
        guard let merger else { throw MergeError.unavailable }
        let id = preparation.featureId
        guard let feature = try store.feature(id: id), feature.status == .review,
            (feature.prUrl ?? "").trimmingCharacters(in: .whitespaces) == preparation.prUrl
        else { throw MergeError.changed(featureId: id) }
        guard merging.insert(id).inserted else { throw MergeError.inFlight(featureId: id) }
        defer { merging.remove(id) }

        let request = preparation.request(options)
        try await merger.merge(request)

        // What happened: gh says little when it isn't on a terminal, so ask GitHub again.
        let after = try? await merger.mergeStatus(of: preparation.prUrl)
        let outcome: MergeOutcome
        if after?.state == .merged {
            outcome = .merged(request.method)
        } else if preparation.status.isMergeQueueEnabled || after?.isInMergeQueue == true {
            outcome = .queued
        } else if request.auto || after?.autoMerge != nil {
            outcome = .autoMergeEnabled(request.method)
        } else {
            // gh succeeded without --auto, so it merged; GitHub just hasn't said so yet. The pending check confirms it.
            outcome = .merged(request.method)
        }
        _ = try? store.addNote(featureId: id, author: Self.userAuthor, kind: .note, body: outcome.note)
        switch outcome {
        case .merged:
            pendingMerges[id] = nil
            await refreshPRState(featureId: id)
            if (try? store.feature(id: id))?.status == .review { pendingMerges[id] = .merging }
        case .autoMergeEnabled(let method): pendingMerges[id] = .autoMerge(method)
        case .queued: pendingMerges[id] = .queued
        }
        return outcome
    }

    /// Turns auto-merge off (`gh pr merge --disable-auto`) and notes it (author `user`). Throws `MergeFailure`.
    public func cancelAutoMerge(featureId: Int64) async throws {
        guard let merger else { throw MergeError.unavailable }
        guard let feature = try store.feature(id: featureId) else { throw StoreError.noSuchFeature(featureId) }
        let url = (feature.prUrl ?? "").trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { throw MergeError.noPullRequest(featureId: featureId) }
        try await merger.disableAutoMerge(prUrl: url)
        pendingMerges[featureId] = nil
        _ = try? store.addNote(
            featureId: featureId, author: Self.userAuthor, kind: .note, body: "Auto-merge cancelled via Foreman")
    }

    /// What the project's repo allows (`gh repo view` in its checkout), for its settings.
    public func repoMergeSettings(projectId: Int64) async throws -> RepoMergeSettings {
        guard let merger else { throw MergeError.unavailable }
        guard let project = try store.project(id: projectId) else { throw StoreError.noSuchProject(projectId) }
        return try await merger.repoMergeSettings(.checkout(path: project.repoPath))
    }

    // MARK: - Worktree cleanup

    /// Features a session holds: their latest run's terminal is open (the launcher is asked now; a terminal the last
    /// poll saw counts too), or they are starting or queued. Throws if the launcher can't be asked.
    private func sessionFeatureIds() async throws -> Set<Int64> {
        let runs = try store.latestRuns()
        let candidates = Set(runs.values.compactMap(\.ghosttyTerminalId))
        let live = try await launcher.poll(candidates: candidates).live.union(liveTerminalIds)
        var ids = starting.union(queue)
        for (featureId, run) in runs {
            if let terminal = run.ghosttyTerminalId, live.contains(terminal) { ids.insert(featureId) }
        }
        return ids
    }

    /// Which features, and which worktrees, a session holds right now.
    private struct SessionGuard {
        var featureIds: Set<Int64>
        var worktreeNames: Set<String>
        /// Why sessions couldn't be listed. When set, nothing may be cleaned up.
        var error: String?

        /// A session holds the feature itself, or another feature's session runs in the same worktree.
        func holds(featureId: Int64, worktree name: String?) -> Bool {
            featureIds.contains(featureId) || name.map(worktreeNames.contains) == true
        }
    }

    private func sessionGuard() async -> SessionGuard {
        do {
            let ids = try await sessionFeatureIds()
            let runs = try store.latestRuns()
            let names = ids.compactMap { runs[$0]?.worktreeName }.filter { !$0.isEmpty }
            return SessionGuard(featureIds: ids, worktreeNames: Set(names), error: nil)
        } catch {
            return SessionGuard(featureIds: [], worktreeNames: [], error: error.localizedDescription)
        }
    }

    /// Removes a done or dropped feature's worktree (and, if the project says so, its merged branch), unless a session
    /// of it is open or it has uncommitted changes. Notes the outcome on the feature and returns it; `report.blocker`
    /// says why the worktree was kept. Throws `CoordinatorError.noWorktree` if it has none.
    @discardableResult
    public func cleanUpWorktree(featureId: Int64) async throws -> WorktreeCleanupReport {
        guard let detail = try store.detail(featureId: featureId) else { throw StoreError.noSuchFeature(featureId) }
        guard let report = await cleanUp(detail) else { throw CoordinatorError.noWorktree(featureId: featureId) }
        return report
    }

    /// The project's done and dropped features that still have a worktree, each with what would keep it.
    public func planWorktreeCleanup(projectId: Int64) async throws -> WorktreeCleanupPlan {
        guard let project = try store.project(id: projectId) else { throw StoreError.noSuchProject(projectId) }
        let sessions = await sessionGuard()
        var candidates: [WorktreeCandidate] = []
        for feature in try store.features(projectId: projectId, statuses: [.done, .dropped]) {
            guard let id = feature.id else { continue }
            let runs = try store.runs(featureId: id)
            let name = WorktreeCleaner.worktreeName(runs: runs)
            if let candidate = await worktreeCleaner.inspect(
                feature: feature, project: project, runs: runs,
                hasSession: sessions.holds(featureId: id, worktree: name), livenessError: sessions.error)
            {
                candidates.append(candidate)
            }
        }
        return WorktreeCleanupPlan(
            projectId: projectId, projectName: project.name, deletesMergedBranches: project.deleteMergedBranch,
            candidates: candidates)
    }

    /// Cleans up the plan's removable worktrees, each one checked again first (status, session, uncommitted changes).
    /// Notes each outcome on its feature.
    @discardableResult
    public func cleanUpWorktrees(_ plan: WorktreeCleanupPlan) async -> [WorktreeCleanupReport] {
        var reports: [WorktreeCleanupReport] = []
        for candidate in plan.toRemove {
            guard let detail = try? store.detail(featureId: candidate.featureId),
                let report = await cleanUp(detail)
            else { continue }
            reports.append(report)
        }
        return reports
    }

    /// Inspects and cleans up the feature's worktree after a fresh session check, and notes the outcome.
    @discardableResult
    private func cleanUp(_ detail: FeatureDetail) async -> WorktreeCleanupReport? {
        let id = detail.feature.id ?? 0
        let sessions = await sessionGuard()
        let report = await worktreeCleaner.cleanUp(
            feature: detail.feature, project: detail.project, runs: detail.runs,
            hasSession: sessions.holds(featureId: id, worktree: WorktreeCleaner.worktreeName(runs: detail.runs)),
            livenessError: sessions.error, deleteBranch: detail.project.deleteMergedBranch)
        if let report {
            _ = try? store.addNote(featureId: id, author: Self.author, kind: .note, body: report.summary)
        }
        return report
    }

    /// After a merge moved the feature to done: cleans up its worktree if the project says so. While a session of it
    /// is open (or Ghostty can't be asked) it waits in `pendingCleanups` instead; `closeFinishedSessions` ends a tmux
    /// one once its claude is idle.
    private func cleanUpAfterMerge(featureId: Int64) async {
        guard let detail = try? store.detail(featureId: featureId), detail.project.cleanUpOnMerge,
            let name = WorktreeCleaner.worktreeName(runs: detail.runs),
            ClaudeCommand.directoryExists(WorktreeCleaner.path(repo: detail.project.repoPath, name: name))
        else { return }
        let sessions = await sessionGuard()
        if sessions.error != nil || sessions.holds(featureId: featureId, worktree: name) {
            if pendingCleanups.insert(featureId).inserted, sessions.error == nil {
                _ = try? store.addNote(
                    featureId: featureId, author: Self.author, kind: .note,
                    body: "Worktree \(name) is kept while its session is open; Foreman removes it once the session ends.")
            }
            return
        }
        await cleanUp(detail)
    }

    /// Cleans up the worktrees waiting for their session to end, once it has. One whose feature left `done` (or whose
    /// project stopped cleaning up on merge) leaves the wait untouched.
    private func runPendingCleanups() async {
        guard !pendingCleanups.isEmpty else { return }
        let sessions = await sessionGuard()
        guard sessions.error == nil else { return }
        for featureId in pendingCleanups.sorted() {
            guard let detail = try? store.detail(featureId: featureId), detail.feature.status == .done,
                detail.project.cleanUpOnMerge
            else {
                pendingCleanups.remove(featureId)
                continue
            }
            guard !sessions.holds(featureId: featureId, worktree: WorktreeCleaner.worktreeName(runs: detail.runs))
            else { continue }
            pendingCleanups.remove(featureId)
            await cleanUp(detail)
        }
    }

    /// Runs `refreshLiveness`, `refreshPRStates`, `refreshPendingMerges` and `refreshUsage`, each every
    /// `refreshIntervals()` of its loop, until the task is cancelled. The loops are independent child tasks, so a slow
    /// `gh` never delays liveness or the queue.
    public func runBackgroundRefresh() async {
        await withDiscardingTaskGroup { group in
            group.addTask { await self.repeatEvery(.liveness) { await $0.refreshLiveness() } }
            group.addTask { await self.repeatEvery(.prs) { await $0.refreshPRStates() } }
            group.addTask { await self.repeatEvery(.merges) { await $0.refreshPendingMerges() } }
            group.addTask { await self.repeatEvery(.usage) { await $0.refreshUsage() } }
        }
    }

    /// Asks `runBackgroundRefresh` to run `loop` at its next tick, then wait a full interval again. Going through the
    /// loop, rather than calling its refresh here, means a refresh never runs twice at once. Does nothing without a
    /// running `runBackgroundRefresh`.
    public func refreshNow(_ loop: RefreshLoop) {
        wakeRequests.insert(loop)
    }

    /// Runs `body`, then waits `refreshIntervals()[loop]` (or until `refreshNow(loop)`), until the task is cancelled.
    /// The wait is in `refreshTick` steps, so a changed interval counts from the last run straight away.
    private func repeatEvery(_ loop: RefreshLoop, _ body: (ExecutionCoordinator) async -> Void) async {
        let clock = ContinuousClock()
        while !Task.isCancelled {
            wakeRequests.remove(loop)
            await body(self)
            let ranAt = clock.now
            while wakeRequests.remove(loop) == nil {
                let remaining = refreshIntervals()[loop] - (clock.now - ranAt)
                if remaining <= .zero { break }
                do {
                    try await Task.sleep(for: min(remaining, refreshTick))
                } catch {
                    return
                }
            }
        }
    }
}
