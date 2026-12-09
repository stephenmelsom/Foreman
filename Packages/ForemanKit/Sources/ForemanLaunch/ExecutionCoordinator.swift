import Foundation
import ForemanStore
import Observation

/// Why a coordinator action couldn't run.
public enum CoordinatorError: Error, Sendable, Equatable, LocalizedError {
    /// The feature has never been executed, so there's nothing to resume.
    case noRun(featureId: Int64)
    /// The feature has no open terminal to focus.
    case notLive(featureId: Int64)

    public var errorDescription: String? {
        switch self {
        case .noRun(let id): "Feature #\(id) has never been executed."
        case .notLive(let id): "Feature #\(id) has no open terminal."
        }
    }
}

/// The app's single entry point for running features: Execute, bulk Execute, Resume, Focus, liveness, the queue and
/// PR state refresh. Owns no UI; the app observes it.
///
/// Execute for one feature: make a session UUID, insert a `Run`, set the status to `in_progress` if it was
/// `idea`/`ready` (author `foreman`), open the tab, store its terminal id on the run.
@MainActor
@Observable
public final class ExecutionCoordinator {
    /// Author of every write the coordinator makes on its own.
    public static let author = "foreman"

    public let store: FeatureStore
    public let launcher: any TerminalLauncher
    public let prChecker: any PRStatusChecker

    /// Feature ids waiting for a free slot, in start order. In memory only: lost when the app quits.
    public private(set) var queue: [Int64] = []
    /// Terminal ids Ghostty reported at the last `refreshLiveness()` (plus the ones opened since).
    public private(set) var liveTerminalIds: Set<String> = []
    /// The last error from a background refresh, for the UI to show.
    public var lastError: String?
    /// Every feature's most recent run, as of the last `refreshLiveness()` (plus the ones started since).
    public private(set) var latestRuns: [Int64: Run] = [:]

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

    /// Live sessions per project that hold a slot: a live terminal whose feature isn't in `review`, `done` or `dropped`.
    func liveCountByProject(features: [Int64: Feature]) -> [Int64: Int] {
        var counts: [Int64: Int] = [:]
        for (featureId, _) in latestRuns where isLive(featureId: featureId) {
            guard let feature = features[featureId], Self.holdsSlot(feature.status) else { continue }
            counts[feature.projectId, default: 0] += 1
        }
        return counts
    }

    static func holdsSlot(_ status: FeatureStatus) -> Bool {
        !(status == .review || status.isClosed)
    }

    // MARK: - Planning and executing

    /// Plans a bulk Execute of `featureIds` (see `BatchPlanner`). Ids with no feature are left out.
    public func plan(featureIds: [Int64]) throws -> BatchPlan {
        let all = Dictionary(try store.features().map { ($0.id ?? 0, $0) }, uniquingKeysWith: { a, _ in a })
        let projects = Dictionary(try store.projects().map { ($0.id ?? 0, $0) }, uniquingKeysWith: { a, _ in a })
        let live = Set(latestRuns.keys.filter { isLive(featureId: $0) })
        return BatchPlanner.plan(
            features: featureIds.compactMap { all[$0] },
            projects: projects,
            liveCountByProject: liveCountByProject(features: all),
            liveFeatureIds: live,
            queuedFeatureIds: Set(queue))
    }

    /// Starts `plan.toStart` (one new Ghostty window when there are two or more, else a tab) and queues `plan.toQueue`.
    public func execute(_ plan: BatchPlan) async throws {
        for feature in plan.toQueue {
            if let id = feature.id, !queue.contains(id) { queue.append(id) }
        }
        guard !plan.toStart.isEmpty else { return }
        try await start(plan.toStart, newWindow: plan.toStart.count >= 2)
    }

    /// Execute one feature now, ignoring the parallel cap.
    public func execute(featureId: Int64) async throws {
        guard let feature = try store.feature(id: featureId) else { throw StoreError.noSuchFeature(featureId) }
        removeFromQueue(featureId: featureId)
        try await start([feature], newWindow: false)
    }

    /// Inserts a run per feature, marks idea/ready ones in progress, opens their tabs in one launcher call and stores
    /// the terminal ids. On failure, notes the failure on every feature whose tab didn't open and rethrows.
    private func start(_ features: [Feature], newWindow: Bool) async throws {
        var specs: [LaunchSpec] = []
        var runs: [Int64: Run] = [:]
        for planned in features {
            // The plan may be a moment old: use the stored status and title.
            guard let id = planned.id, let feature = try store.feature(id: id) else { continue }
            guard let project = try store.project(id: feature.projectId) else {
                throw StoreError.noSuchProject(feature.projectId)
            }
            let spec = ClaudeCommand.start(feature: feature, project: project, sessionId: UUID(), databasePath: store.path)
            let run = try store.addRun(
                Run(
                    featureId: id,
                    sessionId: spec.environment[ClaudeCommand.sessionIdKey] ?? "",
                    worktreeName: project.useWorktree ? feature.worktreeName : nil,
                    workingDirectory: project.repoPath))
            if feature.status == .idea || feature.status == .ready {
                try store.updateFeature(id: id, FeatureChange(status: .inProgress), author: Self.author)
            }
            specs.append(spec)
            runs[id] = run
            latestRuns[id] = run
        }
        try await launch(specs, newWindow: newWindow, runs: runs, action: "Execute")
    }

    /// Opens `specs`, records the terminal ids on `runs`, notes failures.
    private func launch(_ specs: [LaunchSpec], newWindow: Bool, runs: [Int64: Run], action: String) async throws {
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
        for terminal in launched {
            guard var run = runs[terminal.featureId], let runId = run.id else { continue }
            try store.setTerminalId(runId: runId, terminalId: terminal.terminalId)
            run.ghosttyTerminalId = terminal.terminalId
            latestRuns[terminal.featureId] = run
            liveTerminalIds.insert(terminal.terminalId)
            opened.insert(terminal.featureId)
        }
        guard let failure else { return }
        let reason = failure.localizedDescription
        for spec in specs where !opened.contains(spec.featureId) {
            _ = try? store.addNote(
                featureId: spec.featureId, author: Self.author, kind: .note,
                body: "\(action) failed: Foreman couldn't open the Ghostty tab. \(reason)")
        }
        throw failure
    }

    /// Reopens the feature's latest session (`claude --resume`) in a new tab, recorded as a new run with the same
    /// session id.
    public func resume(featureId: Int64) async throws {
        guard let detail = try store.detail(featureId: featureId) else { throw StoreError.noSuchFeature(featureId) }
        guard let last = detail.runs.last else { throw CoordinatorError.noRun(featureId: featureId) }
        let spec = ClaudeCommand.resume(run: last, feature: detail.feature, project: detail.project, databasePath: store.path)
        let run = try store.addRun(
            Run(featureId: featureId, sessionId: last.sessionId, worktreeName: last.worktreeName,
                workingDirectory: spec.workingDirectory))
        latestRuns[featureId] = run
        try await launch([spec], newWindow: false, runs: [featureId: run], action: "Resume")
    }

    /// Focuses the feature's live terminal.
    public func focus(featureId: Int64) async throws {
        let run = try latestRuns[featureId] ?? store.runs(featureId: featureId).last
        guard let terminal = run?.ghosttyTerminalId else { throw CoordinatorError.notLive(featureId: featureId) }
        try await launcher.focus(terminalId: terminal)
    }

    public func removeFromQueue(featureId: Int64) {
        queue.removeAll { $0 == featureId }
    }

    // MARK: - Refresh

    /// Asks Ghostty which terminals exist, then starts queued features whose project has a free slot.
    /// A slot frees when a session's terminal closes or its feature reaches `review`.
    public func refreshLiveness() async {
        do {
            liveTerminalIds = try await launcher.liveTerminalIds()
            latestRuns = try store.latestRuns()
        } catch {
            lastError = error.localizedDescription
            return
        }
        await drainQueue()
    }

    /// Starts queued features, in order, while their project has a free slot. Drops closed or deleted ones.
    private func drainQueue() async {
        guard !queue.isEmpty else { return }
        do {
            let all = Dictionary(try store.features().map { ($0.id ?? 0, $0) }, uniquingKeysWith: { a, _ in a })
            let projects = Dictionary(try store.projects().map { ($0.id ?? 0, $0) }, uniquingKeysWith: { a, _ in a })
            var live = liveCountByProject(features: all)
            for featureId in queue {
                guard let feature = all[featureId], !feature.status.isClosed else {
                    removeFromQueue(featureId: featureId)
                    continue
                }
                guard feature.status != .review else { continue }
                let cap = max(1, projects[feature.projectId]?.maxParallel ?? 1)
                guard live[feature.projectId, default: 0] < cap else { continue }
                // Leave the queue before starting, so a failed launch isn't retried (and noted) every refresh.
                removeFromQueue(featureId: featureId)
                live[feature.projectId, default: 0] += 1
                try await start([feature], newWindow: false)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// For features in `review` with a `prUrl`: records `prState`, moves merged ones to `done`, notes closed ones.
    public func refreshPRStates() async {
        let reviewing: [Feature]
        do {
            reviewing = try store.features(statuses: [.review])
        } catch {
            lastError = error.localizedDescription
            return
        }
        for feature in reviewing {
            guard let id = feature.id, let url = feature.prUrl?.trimmingCharacters(in: .whitespaces), !url.isEmpty
            else { continue }
            do {
                let state = try await prChecker.state(of: url)
                guard state != feature.prState else { continue }
                switch state {
                case .merged:
                    do {
                        try store.updateFeature(
                            id: id, FeatureChange(status: .done, prState: .merged, statusNote: "pull request merged"),
                            author: Self.author)
                    } catch let violation as DoneContractViolation {
                        // The project's contract wants more than a PR (e.g. a branch): record the state only.
                        try store.updateFeature(id: id, FeatureChange(prState: .merged), author: Self.author)
                        lastError = "#\(id) was merged but can't move to Done: \(violation.localizedDescription)"
                    }
                case .closed:
                    try store.updateFeature(id: id, FeatureChange(prState: .closed), author: Self.author)
                    try store.addNote(
                        featureId: id, author: Self.author, kind: .note,
                        body: "The pull request was closed without merging: \(url)")
                case .open:
                    try store.updateFeature(id: id, FeatureChange(prState: .open), author: Self.author)
                }
            } catch {
                lastError = "#\(id): \(error.localizedDescription)"
            }
        }
    }

    /// Calls `refreshLiveness` every `liveness` and `refreshPRStates` every `prs`, until the task is cancelled.
    public func runBackgroundRefresh(liveness: Duration = .seconds(3), prs: Duration = .seconds(300)) async {
        let clock = ContinuousClock()
        var nextPRCheck = clock.now
        while !Task.isCancelled {
            await refreshLiveness()
            if clock.now >= nextPRCheck {
                await refreshPRStates()
                nextPRCheck = clock.now.advanced(by: prs)
            }
            do {
                try await Task.sleep(for: liveness)
            } catch {
                return
            }
        }
    }
}
