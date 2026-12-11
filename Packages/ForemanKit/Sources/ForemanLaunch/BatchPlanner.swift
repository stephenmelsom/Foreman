import Foundation
import ForemanStore

public enum SkipReason: Sendable, Hashable {
    /// Already `in_progress` with a live terminal.
    case alreadyRunning
    /// `done` or `dropped`.
    case closed(FeatureStatus)
    /// Already waiting in the queue.
    case alreadyQueued
    /// The project uses worktrees and Claude Code doesn't trust its repo yet.
    case untrustedWorkspace
    /// Blocked by these features, which were dropped: the user decides (remove the dependency, or drop it too).
    case blockerDropped([Int64])

    public var description: String {
        switch self {
        case .alreadyRunning: "already running"
        case .closed(let status): "already \(status.title.lowercased())"
        case .alreadyQueued: "already queued"
        case .untrustedWorkspace: "Claude Code doesn't trust this repo yet"
        case .blockerDropped(let ids): "blocked by dropped \(BatchPlan.list(ids))"
        }
    }
}

/// What a bulk Execute will do, shown in the confirmation sheet before anything starts.
public struct BatchPlan: Sendable, Hashable {
    /// Start now, in order.
    public var toStart: [Feature]
    /// Wait in the queue, in order: for a free slot (`Project.maxParallel`), or for their blockers to be done.
    public var toQueue: [Feature]
    /// Queued features that wait on blockers (not a slot): feature id → the open blockers' ids.
    public var waitingOn: [Int64: [Int64]]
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

    public init(
        toStart: [Feature] = [], toQueue: [Feature] = [], waitingOn: [Int64: [Int64]] = [:], skipped: [Skipped] = [],
        warnings: [String] = []
    ) {
        self.toStart = toStart
        self.toQueue = toQueue
        self.waitingOn = waitingOn
        self.skipped = skipped
        self.warnings = warnings
    }

    public var isEmpty: Bool { toStart.isEmpty && toQueue.isEmpty }

    /// `#3, #4`.
    public static func list(_ ids: [Int64]) -> String {
        ids.map { "#\($0)" }.joined(separator: ", ")
    }
}

/// Pure planning: which features start, which queue, which are skipped. No I/O.
public enum BatchPlanner {
    /// - Parameters:
    ///   - features: the selection, in the order the user sees it.
    ///   - projects: by id, for every feature's project.
    ///   - liveCountByProject: live sessions per project right now.
    ///   - liveFeatureIds: features with a live terminal.
    ///   - queuedFeatureIds: features already in the queue.
    ///   - graph: which features block which. A feature with an open blocker (not yet done) is queued without taking
    ///     a slot, to start once its blockers are done; one with a dropped blocker is skipped.
    ///
    /// A feature listed twice is planned once. A project missing from `projects` gets one slot.
    public static func plan(
        features: [Feature],
        projects: [Int64: Project],
        liveCountByProject: [Int64: Int],
        liveFeatureIds: Set<Int64>,
        queuedFeatureIds: Set<Int64>,
        graph: DependencyGraph = .empty
    ) -> BatchPlan {
        var plan = BatchPlan()
        var seen: Set<Int64> = []
        var startedByProject: [Int64: Int] = [:]
        var projectOrder: [Int64] = []

        for feature in features {
            let id = feature.id ?? 0
            guard seen.insert(id).inserted else { continue }
            if feature.status.isClosed {
                plan.skipped.append(.init(feature: feature, reason: .closed(feature.status)))
                continue
            }
            if liveFeatureIds.contains(id) {
                plan.skipped.append(.init(feature: feature, reason: .alreadyRunning))
                continue
            }
            if queuedFeatureIds.contains(id) {
                plan.skipped.append(.init(feature: feature, reason: .alreadyQueued))
                continue
            }
            let dropped = graph.droppedBlockers(of: id)
            if !dropped.isEmpty {
                plan.skipped.append(.init(feature: feature, reason: .blockerDropped(dropped)))
                continue
            }
            let open = graph.openBlockers(of: id)
            if !open.isEmpty {
                plan.toQueue.append(feature)
                plan.waitingOn[id] = open
                continue
            }
            let projectId = feature.projectId
            if !projectOrder.contains(projectId) { projectOrder.append(projectId) }
            let cap = max(1, projects[projectId]?.maxParallel ?? 1)
            let live = liveCountByProject[projectId] ?? 0
            let started = startedByProject[projectId] ?? 0
            if live + started < cap {
                plan.toStart.append(feature)
                startedByProject[projectId] = started + 1
            } else {
                plan.toQueue.append(feature)
            }
        }

        for projectId in projectOrder {
            guard let project = projects[projectId], !project.useWorktree else { continue }
            let started = startedByProject[projectId] ?? 0
            let total = (liveCountByProject[projectId] ?? 0) + started
            if started > 0, total >= 2 {
                plan.warnings.append(
                    "\(project.name) doesn't use worktrees: \(total) sessions will share one checkout unless its "
                        + "CLAUDE.md makes each create its own worktree.")
            }
        }
        let planned = Set((plan.toStart + plan.toQueue).map { $0.id ?? 0 })
        // A blocker that nothing will move: not in this run, not running or queued, and not yet worked on.
        for feature in plan.toQueue {
            let id = feature.id ?? 0
            let stuck = (plan.waitingOn[id] ?? []).filter { blocker in
                guard let status = graph.statuses[blocker], status == .idea || status == .ready else { return false }
                return !planned.contains(blocker) && !queuedFeatureIds.contains(blocker)
                    && !liveFeatureIds.contains(blocker)
            }
            if !stuck.isEmpty {
                plan.warnings.append(
                    "#\(id) \(ClaudeCommand.lineTitle(feature.title)) waits on \(BatchPlan.list(stuck)), which "
                        + (stuck.count == 1 ? "isn't" : "aren't") + " selected, running or queued.")
            }
        }
        var warned: Set<Int64> = []
        for feature in features where feature.status == .idea && planned.contains(feature.id ?? 0) {
            guard warned.insert(feature.id ?? 0).inserted else { continue }
            plan.warnings.append(
                "#\(feature.id ?? 0) \(ClaudeCommand.lineTitle(feature.title)) is still an idea: its spec may be thin.")
        }
        return plan
    }
}
