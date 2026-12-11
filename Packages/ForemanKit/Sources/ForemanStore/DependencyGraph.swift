import Foundation

/// Which features block which, with every feature's status: the "blocked by" graph, as one snapshot.
///
/// A blocker is *open* until it is `done` (its work merged). A `dropped` blocker never clears: the feature waits on
/// work that won't happen, so it is reported apart (`droppedBlockers`) for the user to decide.
/// Pure: built by `FeatureStore.dependencyGraph()` and used by the store, the planner, the queue, MCP and the app.
public struct DependencyGraph: Sendable, Hashable {
    /// Feature id → the ids of the features blocking it.
    public private(set) var blockedBy: [Int64: Set<Int64>]
    /// Feature id → its status. A blocker missing here counts as open.
    public private(set) var statuses: [Int64: FeatureStatus]

    public init(blockedBy: [Int64: Set<Int64>] = [:], statuses: [Int64: FeatureStatus] = [:]) {
        self.blockedBy = blockedBy.filter { !$0.value.isEmpty }
        self.statuses = statuses
    }

    /// Builds the graph from `(feature, blocker)` edges.
    public init(edges: [(featureId: Int64, blockedBy: Int64)], statuses: [Int64: FeatureStatus]) {
        var map: [Int64: Set<Int64>] = [:]
        for edge in edges { map[edge.featureId, default: []].insert(edge.blockedBy) }
        self.init(blockedBy: map, statuses: statuses)
    }

    public static let empty = DependencyGraph()

    /// Every blocker of `id`, sorted.
    public func blockers(of id: Int64) -> [Int64] {
        (blockedBy[id] ?? []).sorted()
    }

    /// Blockers of `id` that aren't `done` or `dropped`, sorted.
    public func openBlockers(of id: Int64) -> [Int64] {
        blockers(of: id).filter { blocker in
            guard let status = statuses[blocker] else { return true }
            return !status.isClosed
        }
    }

    /// Blockers of `id` that were dropped, sorted.
    public func droppedBlockers(of id: Int64) -> [Int64] {
        blockers(of: id).filter { statuses[$0] == .dropped }
    }

    /// Whether `id` can't start yet: some blocker is open or dropped.
    public func isBlocked(_ id: Int64) -> Bool {
        blockers(of: id).contains { statuses[$0] != .done }
    }

    /// The features `id` blocks, sorted.
    public func dependents(of id: Int64) -> [Int64] {
        blockedBy.compactMap { $0.value.contains(id) ? $0.key : nil }.sorted()
    }

    /// Whether making `featureId` blocked by `blocker` would close a loop: `blocker` is `featureId` itself, or
    /// already waits (directly or not) on `featureId`.
    public func wouldCreateCycle(featureId: Int64, blockedBy blocker: Int64) -> Bool {
        if featureId == blocker { return true }
        var seen: Set<Int64> = []
        var stack = [blocker]
        while let next = stack.popLast() {
            if next == featureId { return true }
            guard seen.insert(next).inserted else { continue }
            stack.append(contentsOf: blockedBy[next] ?? [])
        }
        return false
    }
}
