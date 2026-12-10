import ForemanLaunch
import ForemanStore
import Foundation
import Testing
@testable import Foreman

/// The app's Execute paths through the real `ExecutionCoordinator`, with `FakeLauncher` standing in for Ghostty.
@MainActor
@Suite struct ExecuteIntegrationTests {
    /// Waits (up to ~2 s) for an async coordinator action started by the model to land.
    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    private func makeModel() throws -> (TempModel, FakeLauncher) {
        let launcher = FakeLauncher()
        let temp = try TempModel(launcher: launcher)
        temp.model.simulatedLiveIds = nil  // ask the real coordinator
        return (temp, launcher)
    }

    @Test func singleExecuteStartsASessionAndGoesLive() async throws {
        let (temp, launcher) = try makeModel()
        let model = temp.model
        let p = try temp.addProject("repo")
        let f = try temp.store.createFeature(projectId: p, title: "Dark mode", status: .ready).key
        model.reload()  // the model only offers Execute for features it has read

        model.requestExecute(featureIds: [f])
        try await eventually { launcher.openedSpecs.count == 1 }
        #expect(model.activeSheet == nil, "one feature starts without the bulk sheet")

        let spec = try #require(launcher.openedSpecs.first)
        #expect(spec.environment[ClaudeCommand.featureIdKey] == String(f))
        #expect(spec.commandLine.contains("--dangerously-skip-permissions"))
        #expect(spec.commandLine.contains("--worktree"))

        try await eventually { (try? temp.store.feature(id: f))?.status == .inProgress }
        let run = try #require(try temp.store.runs(featureId: f).first)
        #expect(run.ghosttyTerminalId != nil)

        await model.coordinator.refreshLiveness()
        #expect(model.isLive(f))
        #expect(model.runningCount == 1)

        launcher.close(terminalId: run.ghosttyTerminalId!)
        await model.coordinator.refreshLiveness()
        #expect(!model.isLive(f))
    }

    @Test func bulkExecuteShowsPlanThenOpensOneWindowAndQueuesOverflow() async throws {
        let (temp, launcher) = try makeModel()
        let model = temp.model
        let p = try temp.addProject("repo")
        var project = try #require(model.project(id: p))
        project.maxParallel = 2
        model.updateProject(project)
        let ids = try (1...3).map { try temp.store.createFeature(projectId: p, title: "F\($0)", status: .ready).key }
        let done = try temp.store.createFeature(projectId: p, title: "old", status: .done).key
        model.reload()

        model.requestExecute(featureIds: ids + [done])
        guard case .bulkExecute(let plan) = model.activeSheet else {
            Issue.record("expected the bulk sheet, got \(String(describing: model.activeSheet))")
            return
        }
        #expect(plan.toStart.map(\.key) == Array(ids.prefix(2)))
        #expect(plan.toQueue.map(\.key) == [ids[2]])
        #expect(plan.skipped.map(\.feature.key) == [done])

        model.start(plan)
        try await eventually { launcher.openedSpecs.count == 2 }
        #expect(model.isQueued(ids[2]))

        // Closing one session frees a slot: the queued feature starts.
        await model.coordinator.refreshLiveness()
        let firstRun = try #require(try temp.store.runs(featureId: ids[0]).first)
        launcher.close(terminalId: try #require(firstRun.ghosttyTerminalId))
        await model.coordinator.refreshLiveness()
        #expect(launcher.openedSpecs.count == 3)
        #expect(!model.isQueued(ids[2]))
    }

    @Test func closedSessionStallsUntilResumeOrSendBack() async throws {
        let (temp, launcher) = try makeModel()
        let model = temp.model
        let p = try temp.addProject("repo")
        let f = try temp.store.createFeature(projectId: p, title: "Dark mode", status: .ready).key
        model.reload()

        model.requestExecute(featureIds: [f])
        try await eventually { (try? temp.store.runs(featureId: f).first?.ghosttyTerminalId) != nil }
        await model.coordinator.refreshLiveness()
        model.reload()
        func feature() throws -> Feature { try #require(model.feature(id: f)) }
        #expect(!model.isStalled(try feature()))

        let run = try #require(try temp.store.runs(featureId: f).first)
        launcher.close(terminalId: try #require(run.ghosttyTerminalId))
        await model.coordinator.refreshLiveness()
        model.reload()
        #expect(model.isStalled(try feature()))
        #expect(model.canResume(f))
        let ended = try temp.store.notes(featureId: f).filter { $0.body == ExecutionCoordinator.sessionEndedNote }
        #expect(ended.map(\.author) == ["foreman"])

        model.resume(featureId: f)
        try await eventually { launcher.openedSpecs.count == 2 }
        await model.coordinator.refreshLiveness()
        model.reload()
        #expect(model.isLive(f))
        #expect(!model.isStalled(try feature()))

        let resumed = try #require(try temp.store.runs(featureId: f).last?.ghosttyTerminalId)
        launcher.close(terminalId: resumed)
        await model.coordinator.refreshLiveness()
        model.reload()
        #expect(model.isStalled(try feature()))

        model.sendBackToReady(featureId: f)
        #expect(model.feature(id: f)?.status == .ready)
        #expect(!model.isStalled(try feature()))
        #expect(model.canExecute(f))
    }

    /// Send Back tells the session: an ended one is resumed on the note; a live Ghostty tab can't be typed into, so
    /// an alert says to tell it there.
    @Test func sendBackResumesAnEndedSessionAndReportsALiveGhosttyTab() async throws {
        let (temp, launcher) = try makeModel()
        let model = temp.model
        let p = try temp.addProject("repo", doneKind: .manual)
        let f = try temp.store.createFeature(projectId: p, title: "Dark mode", status: .ready).key
        model.reload()
        model.requestExecute(featureIds: [f])
        try await eventually { launcher.openedSpecs.count == 1 }
        try await eventually { (try? temp.store.runs(featureId: f).first?.ghosttyTerminalId) != nil }
        await model.coordinator.refreshLiveness()

        // Live in a Ghostty tab.
        model.setStatus(featureId: f, to: .review)
        model.sendBack(featureId: f, note: "use the system accent")
        try await eventually { model.errorMessage != nil }
        #expect(model.errorMessage?.contains("Ghostty tab") == true)
        #expect(launcher.openedSpecs.count == 1)
        model.errorMessage = nil

        // Ended: resumed on the note.
        launcher.close(terminalId: try #require(try temp.store.runs(featureId: f).first?.ghosttyTerminalId))
        model.setStatus(featureId: f, to: .review)
        model.sendBack(featureId: f, note: "use the system accent")
        try await eventually { launcher.openedSpecs.count == 2 }
        let spec = try #require(launcher.openedSpecs.last)
        #expect(spec.commandLine.contains("--resume"))
        #expect(spec.commandLine.contains("sent back from review for changes: use the system accent."))
        #expect(model.feature(id: f)?.status == .inProgress)
        #expect(model.errorMessage == nil)
    }
}
