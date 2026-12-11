import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

@Suite struct BatchPlannerTests {
    let a = Project(id: 1, name: "Alpha", repoPath: "/a", useWorktree: true, maxParallel: 2)
    let b = Project(id: 2, name: "Beta", repoPath: "/b", useWorktree: false, maxParallel: 1)
    var projects: [Int64: Project] { [1: a, 2: b] }

    @Test func skipsClosedRunningAndQueued() {
        let features: [Feature] = [
            .make(1, status: .done), .make(2, status: .dropped), .make(3), .make(4), .make(5), .make(3),
        ]
        let plan = BatchPlanner.plan(
            features: features, projects: projects, liveCountByProject: [:], liveFeatureIds: [3], queuedFeatureIds: [4])
        #expect(plan.skipped.map(\.feature.id) == [1, 2, 3, 4])
        #expect(plan.skipped.map(\.reason) == [.closed(.done), .closed(.dropped), .alreadyRunning, .alreadyQueued])
        #expect(plan.skipped.map(\.reason.description) == ["already done", "already dropped", "already running", "already queued"])
        #expect(plan.toStart.map(\.id) == [5])
        #expect(plan.toQueue.isEmpty)
        #expect(!plan.isEmpty)
    }

    @Test func capsPerProjectInInputOrder() {
        // Alpha (cap 2) has one live session, Beta (cap 1) none.
        let features: [Feature] = [
            .make(10, project: 1), .make(20, project: 2), .make(11, project: 1), .make(21, project: 2),
            .make(12, project: 1), .make(22, project: 2),
        ]
        let plan = BatchPlanner.plan(
            features: features, projects: projects, liveCountByProject: [1: 1], liveFeatureIds: [], queuedFeatureIds: [])
        #expect(plan.toStart.map(\.id) == [10, 20])
        #expect(plan.toQueue.map(\.id) == [11, 21, 12, 22])
        #expect(plan.warnings.isEmpty)
    }

    @Test func zeroCapStillStartsOne() {
        var tight = a
        tight.maxParallel = 0
        let plan = BatchPlanner.plan(
            features: [.make(1), .make(2)], projects: [1: tight], liveCountByProject: [:], liveFeatureIds: [],
            queuedFeatureIds: [])
        #expect(plan.toStart.map(\.id) == [1])
        #expect(plan.toQueue.map(\.id) == [2])
    }

    @Test func warnsAboutSharedCheckoutsAndIdeas() {
        var shared = b
        shared.maxParallel = 3
        let features: [Feature] = [
            .make(1, project: 2, "One"), .make(2, project: 2, "Two", status: .idea), .make(3, project: 1, "Three"),
            .make(4, project: 1, "Four", status: .idea), .make(5, project: 1, "Five", status: .idea),
        ]
        let plan = BatchPlanner.plan(
            features: features, projects: [1: a, 2: shared], liveCountByProject: [2: 1], liveFeatureIds: [],
            queuedFeatureIds: [])
        #expect(plan.toStart.map(\.id) == [1, 2, 3, 4])
        #expect(plan.toQueue.map(\.id) == [5])
        #expect(
            plan.warnings == [
                "Beta doesn't use worktrees: 3 sessions will share one checkout unless its CLAUDE.md makes each create its own worktree.",
                "#2 Two is still an idea: its spec may be thin.",
                "#4 Four is still an idea: its spec may be thin.",
                "#5 Five is still an idea: its spec may be thin.",
            ])
    }

    @Test func noWorktreeWarningForASingleSession() {
        let plan = BatchPlanner.plan(
            features: [.make(1, project: 2)], projects: projects, liveCountByProject: [:], liveFeatureIds: [],
            queuedFeatureIds: [])
        #expect(plan.toStart.count == 1)
        #expect(plan.warnings.isEmpty)
        // Nothing new starts (all queued): no warning either.
        let queued = BatchPlanner.plan(
            features: [.make(1, project: 2)], projects: projects, liveCountByProject: [2: 1], liveFeatureIds: [],
            queuedFeatureIds: [])
        #expect(queued.toQueue.count == 1)
        #expect(queued.warnings.isEmpty)
    }

    // MARK: - Dependencies

    @Test func blockedFeaturesQueueWithoutTakingASlot() {
        // 1 → 2 → 3 is a chain; 4 is free. Alpha's cap is 2.
        let features: [Feature] = [.make(3), .make(2), .make(1), .make(4)]
        let graph = DependencyGraph(
            blockedBy: [2: [1], 3: [2]], statuses: [1: .ready, 2: .ready, 3: .ready, 4: .ready])
        let plan = BatchPlanner.plan(
            features: features, projects: projects, liveCountByProject: [:], liveFeatureIds: [], queuedFeatureIds: [],
            graph: graph)
        #expect(plan.toStart.map(\.id) == [1, 4], "the waiting ones leave both slots to features that can start")
        #expect(plan.toQueue.map(\.id) == [3, 2])
        #expect(plan.waitingOn == [3: [2], 2: [1]])
        #expect(plan.warnings.isEmpty, "every blocker is in the run")
    }

    @Test func aDoneBlockerClearsButReviewDoesNot() {
        let graph = DependencyGraph(blockedBy: [2: [1], 4: [3]], statuses: [1: .done, 3: .review])
        let plan = BatchPlanner.plan(
            features: [.make(2), .make(4)], projects: projects, liveCountByProject: [:], liveFeatureIds: [],
            queuedFeatureIds: [], graph: graph)
        #expect(plan.toStart.map(\.id) == [2])
        #expect(plan.toQueue.map(\.id) == [4])
        #expect(plan.waitingOn == [4: [3]])
        #expect(plan.warnings.isEmpty, "a blocker in review is on its way")
    }

    @Test func aDroppedBlockerSkips() {
        let graph = DependencyGraph(blockedBy: [2: [1, 3]], statuses: [1: .dropped, 3: .ready])
        let plan = BatchPlanner.plan(
            features: [.make(2)], projects: projects, liveCountByProject: [:], liveFeatureIds: [], queuedFeatureIds: [],
            graph: graph)
        #expect(plan.isEmpty)
        #expect(plan.skipped.map(\.reason) == [.blockerDropped([1])])
        #expect(plan.skipped.first?.reason.description == "blocked by dropped #1")
    }

    @Test func warnsWhenNothingWillClearABlocker() {
        // 5 waits on 6 (ready, not selected), 7 (queued already), 8 (live) and 9 (idea, not selected).
        let graph = DependencyGraph(
            blockedBy: [5: [6, 7, 8, 9]], statuses: [5: .ready, 6: .ready, 7: .ready, 8: .inProgress, 9: .idea])
        let plan = BatchPlanner.plan(
            features: [.make(5, "Screen")], projects: projects, liveCountByProject: [:], liveFeatureIds: [8],
            queuedFeatureIds: [7], graph: graph)
        #expect(plan.toQueue.map(\.id) == [5])
        #expect(plan.warnings == ["#5 Screen waits on #6, #9, which aren't selected, running or queued."])
    }
}
