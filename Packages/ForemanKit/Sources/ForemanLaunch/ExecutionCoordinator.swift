import Foundation
import ForemanStore
import Observation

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
    /// A queued feature couldn't start (Ghostty failed, or the workspace isn't trusted). It has left the queue.
    case launchFailed(featureId: Int64, reason: String)
    /// The feature's session terminal is gone while the feature is still `in_progress` (the run's
    /// `sessionEndedNote` was written). Once per run, even across relaunches.
    case sessionEnded(featureId: Int64)

    public var featureId: Int64 {
        switch self {
        case .queuedFeatureStarted(let id), .launchFailed(let id, _), .sessionEnded(let id): id
        }
    }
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

    public let store: FeatureStore
    public let launcher: any TerminalLauncher
    public let prChecker: any PRStatusChecker

    /// Feature ids waiting for a free slot, in start order. In memory only: lost when the app quits.
    public private(set) var queue: [Int64] = []
    /// The bulk Execute overrides (model, effort) of queued features that had any, applied when they start.
    public private(set) var queuedSettings: [Int64: SessionSettings] = [:]
    /// The app's global defaults (Settings), read at every start.
    public var globalSettings: @MainActor () -> SessionSettings = { .none }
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

    public init(store: FeatureStore, launcher: any TerminalLauncher, prChecker: any PRStatusChecker) {
        self.store = store
        self.launcher = launcher
        self.prChecker = prChecker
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
            queuedFeatureIds: Set(queue))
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
                batch: batch, global: global)
            let run = try store.addRun(
                Run(
                    featureId: id,
                    sessionId: spec.environment[ClaudeCommand.sessionIdKey] ?? "",
                    worktreeName: worktree,
                    workingDirectory: project.repoPath,
                    model: spec.settings.model,
                    effort: spec.settings.effort))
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
    public func resume(featureId: Int64) async throws {
        guard let detail = try store.detail(featureId: featureId) else { throw StoreError.noSuchFeature(featureId) }
        guard let last = detail.runs.last else { throw CoordinatorError.noRun(featureId: featureId) }
        if starting.contains(featureId) || isLive(featureId: featureId) {
            throw CoordinatorError.alreadyRunning(featureId: featureId)
        }
        starting.insert(featureId)
        defer { starting.remove(featureId) }
        let spec = ClaudeCommand.resume(run: last, feature: detail.feature, project: detail.project, databasePath: store.path)
        let run = try store.addRun(
            Run(featureId: featureId, sessionId: last.sessionId, worktreeName: last.worktreeName,
                workingDirectory: spec.workingDirectory, model: spec.settings.model, effort: spec.settings.effort))
        latestRuns[featureId] = run
        try await launch([spec], newWindow: false, runs: [featureId: run], action: "Resume")
    }

    /// Focuses the feature's live terminal.
    public func focus(featureId: Int64) async throws {
        try await launcher.focus(terminalId: try terminalId(featureId: featureId))
    }

    /// Types `text` into the feature's session and presses Return (tmux sessions only).
    public func send(text: String, featureId: Int64) async throws {
        try await launcher.send(text: text, to: try terminalId(featureId: featureId))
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
    }

    // MARK: - Refresh

    /// Asks the launcher which of the latest runs' terminals are live, then starts queued features whose project has
    /// a free slot. A slot frees when a session ends (its tab closes, or its claude exits) or its feature reaches
    /// `review`.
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
        recordEndedRuns()
        await drainQueue()
        await runPendingCleanups()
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
    private func drainQueue() async {
        guard !queue.isEmpty, starting.isEmpty else { return }
        do {
            let projects = Dictionary(try store.projects().map { ($0.id ?? 0, $0) }, uniquingKeysWith: { a, _ in a })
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
                removeFromQueue(featureId: featureId)
                do {
                    if try await start([feature], newWindow: false, batch: batch).contains(featureId) {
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

    /// For features in `review` with a `prUrl`: records `prState`, moves merged ones to `done`, notes closed ones.
    ///
    /// `gh` is slow, so every write is guarded: it only happens if the feature is still in review with the PR URL that
    /// was checked. A feature that changed meanwhile is skipped silently.
    public func refreshPRStates() async {
        let reviewing: [Feature]
        do {
            reviewing = try store.features(statuses: [.review])
        } catch {
            lastError = error.localizedDescription
            return
        }
        for feature in reviewing {
            guard let id = feature.id, let checked = feature.prUrl else { continue }
            let url = checked.trimmingCharacters(in: .whitespaces)
            guard !url.isEmpty else { continue }
            let unchanged: @Sendable (Feature) -> Bool = { $0.status == .review && $0.prUrl == checked }
            do {
                let state = try await prChecker.state(of: url)
                guard state != feature.prState else { continue }
                switch state {
                case .merged:
                    do {
                        try store.updateFeature(
                            id: id, FeatureChange(status: .done, prState: .merged, statusNote: "pull request merged"),
                            author: Self.author, onlyIf: unchanged)
                        await cleanUpAfterMerge(featureId: id)
                    } catch let violation as DoneContractViolation {
                        // The project's contract wants more than a PR (e.g. a branch): record the state only.
                        try store.updateFeature(id: id, FeatureChange(prState: .merged), author: Self.author, onlyIf: unchanged)
                        lastError = "#\(id) was merged but can't move to Done: \(violation.localizedDescription)"
                    }
                case .closed:
                    try store.updateFeature(id: id, FeatureChange(prState: .closed), author: Self.author, onlyIf: unchanged)
                    try store.addNote(
                        featureId: id, author: Self.author, kind: .note,
                        body: "The pull request was closed without merging: \(url)")
                case .open:
                    try store.updateFeature(id: id, FeatureChange(prState: .open), author: Self.author, onlyIf: unchanged)
                }
            } catch StoreError.precondition {
                // Changed since it was read (moved out of review, or a new PR URL): the next refresh sees the new state.
                continue
            } catch {
                lastError = "#\(id): \(error.localizedDescription)"
            }
        }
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
    /// is open (or Ghostty can't be asked) it waits in `pendingCleanups` instead.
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
                    body: "Worktree \(name) is kept while its session is open; Foreman removes it once the terminal closes.")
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

    /// Runs `refreshLiveness` every `liveness` and `refreshPRStates` every `prs`, until the task is cancelled.
    /// The two loops are independent child tasks, so a slow `gh` never delays liveness or the queue.
    public func runBackgroundRefresh(liveness: Duration = .seconds(3), prs: Duration = .seconds(300)) async {
        await withDiscardingTaskGroup { group in
            group.addTask { await self.repeatEvery(liveness) { await $0.refreshLiveness() } }
            group.addTask { await self.repeatEvery(prs) { await $0.refreshPRStates() } }
        }
    }

    /// Runs `body`, then sleeps `interval`, until the task is cancelled.
    private func repeatEvery(_ interval: Duration, _ body: (ExecutionCoordinator) async -> Void) async {
        while !Task.isCancelled {
            await body(self)
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
        }
    }
}
