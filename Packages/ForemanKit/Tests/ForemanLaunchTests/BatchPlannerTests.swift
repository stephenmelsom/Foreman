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
}
