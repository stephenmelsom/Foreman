import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

/// `refreshLiveness` ends the tmux sessions of `done` and `dropped` features: dead ones at once, live ones once
/// claude is idle at its prompt.
@MainActor
@Suite struct SessionCloseTests {
    let temp: TempStore
    let launcher = FakeLauncher()
    let prs = FakePRChecker()
    let coordinator: ExecutionCoordinator
    let transcripts: FakeTranscripts

    init() async throws {
        temp = try TempStore()
        coordinator = ExecutionCoordinator(store: temp.store, launcher: launcher, prChecker: prs)
        coordinator.trustCheck = { _ in true }
        transcripts = FakeTranscripts(in: temp.dir)
        coordinator.usageReader = transcripts.reader
        await launcher.useTmuxIds()
    }

    var store: FeatureStore { temp.store }

    /// Executes a feature (live session `foreman-N`), writes its transcript (unless `idle` is nil), then moves it to
    /// `status`. Returns its id, run and terminal.
    func executed(_ status: FeatureStatus, idle: Bool? = true) async throws -> (Int64, Run, String) {
        let p = try store.projects().first
            ?? store.addProject(Project(name: "Alpha", repoPath: temp.dir.appendingPathComponent("alpha").path, useWorktree: false))
        let f = try store.createFeature(projectId: p.id!, title: "Thing", status: .ready)
        try await coordinator.execute(featureId: f.id!)
        let run = try #require(try store.runs(featureId: f.id!).last)
        if let idle { try transcripts.write(sessionId: run.sessionId, idle: idle) }
        try store.updateFeature(id: f.id!, FeatureChange(status: status), author: "user", enforceContract: false)
        return (f.id!, run, try #require(run.ghosttyTerminalId))
    }

    func notes(_ id: Int64) throws -> [String] { try store.notes(featureId: id).map(\.body) }

    @Test func aDoneFeaturesIdleSessionIsClosedAndEnded() async throws {
        let (id, run, terminal) = try await executed(.done)
        #expect(terminal == "foreman-1")

        await coordinator.refreshLiveness()

        #expect(await launcher.closedIds == [terminal])
        #expect(!coordinator.isLive(featureId: id))
        #expect(try store.runs(featureId: id).last?.endedAt != nil, "ended in the same poll")
        #expect(try store.runs(featureId: id).last?.id == run.id)
        let note = try #require(try store.notes(featureId: id).last)
        #expect(note.author == "foreman")
        #expect(note.body == "Closed its session: the feature is done and claude was idle at its prompt.")
        #expect(coordinator.lastError == nil)

        await coordinator.refreshLiveness()
        #expect(await launcher.closedIds == [terminal], "nothing left to close")
    }

    @Test func aDroppedFeaturesIdleSessionIsClosed() async throws {
        let (id, _, terminal) = try await executed(.dropped)
        await coordinator.refreshLiveness()
        #expect(await launcher.closedIds == [terminal])
        #expect(try notes(id).last == "Closed its session: the feature is dropped and claude was idle at its prompt.")
    }

    @Test func aDeadSessionIsRemovedAndItsExitStillNoted() async throws {
        let (id, _, terminal) = try await executed(.done, idle: nil)
        await launcher.close(terminal, exit: TerminalExit(status: 0))

        await coordinator.refreshLiveness()

        #expect(await launcher.closedIds == [terminal])
        #expect(try notes(id).last == "Session ended: \(TerminalExit(status: 0).summary).")
        #expect(try store.runs(featureId: id).last?.endedAt != nil)
    }

    @Test func aSessionInATurnWaitsUntilItIsIdle() async throws {
        let (id, run, terminal) = try await executed(.done, idle: false)

        await coordinator.refreshLiveness()
        #expect(await launcher.closedIds.isEmpty)
        #expect(coordinator.isLive(featureId: id))
        #expect(try store.runs(featureId: id).last?.endedAt == nil)

        try transcripts.write(sessionId: run.sessionId, idle: true)
        await coordinator.refreshLiveness()
        #expect(await launcher.closedIds == [terminal])
    }

    @Test func aLiveSessionWhoseActivityCantBeReadIsLeftOpen() async throws {
        let (id, _, _) = try await executed(.done, idle: nil)
        await coordinator.refreshLiveness()
        #expect(await launcher.closedIds.isEmpty, "no transcript")

        try transcripts.write(sessionId: try #require(try store.runs(featureId: id).last).sessionId, idle: true)
        coordinator.usageReader = nil
        await coordinator.refreshLiveness()
        #expect(await launcher.closedIds.isEmpty, "no reader")
        #expect(coordinator.isLive(featureId: id))
    }

    @Test func openFeaturesSessionsAreLeftAlone() async throws {
        let (inProgress, _, _) = try await executed(.inProgress)
        let (review, _, _) = try await executed(.review)
        let (dead, _, deadTerminal) = try await executed(.review, idle: nil)
        await launcher.close(deadTerminal, exit: TerminalExit(status: 1))

        await coordinator.refreshLiveness()

        #expect(await launcher.closedIds.isEmpty)
        #expect(coordinator.isLive(featureId: inProgress))
        #expect(coordinator.isLive(featureId: review))
        #expect(!coordinator.isLive(featureId: dead))
    }

    @Test func ghosttyTabsAreNeverClosed() async throws {
        let launcher = FakeLauncher()
        let coordinator = ExecutionCoordinator(store: store, launcher: launcher, prChecker: prs)
        coordinator.trustCheck = { _ in true }
        coordinator.usageReader = transcripts.reader
        let p = try store.addProject(Project(name: "Beta", repoPath: temp.dir.path, useWorktree: false))
        let f = try store.createFeature(projectId: p.id!, title: "Tab", status: .ready)
        try await coordinator.execute(featureId: f.id!)
        let run = try #require(try store.runs(featureId: f.id!).last)
        #expect(run.ghosttyTerminalId == "term-1")
        try transcripts.write(sessionId: run.sessionId, idle: true)
        try store.updateFeature(id: f.id!, FeatureChange(status: .done), author: "user", enforceContract: false)

        await coordinator.refreshLiveness()

        #expect(await launcher.closedIds.isEmpty)
        #expect(coordinator.isLive(featureId: f.id!))
    }

    @Test func aFailedCloseIsReportedAndRetried() async throws {
        let (id, _, terminal) = try await executed(.done)
        await launcher.setCloseFailure(.tmux(message: "server exited unexpectedly"))

        await coordinator.refreshLiveness()
        #expect(coordinator.lastError == "#\(id): \(LaunchError.tmux(message: "server exited unexpectedly").localizedDescription)")
        #expect(coordinator.isLive(featureId: id))
        #expect(try store.runs(featureId: id).last?.endedAt == nil)

        await launcher.setCloseFailure(nil)
        await coordinator.refreshLiveness()
        #expect(await launcher.closedIds == [terminal])
        #expect(!coordinator.isLive(featureId: id))
    }
}
