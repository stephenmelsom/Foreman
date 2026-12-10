import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

/// Send Back tells the feature's session what to change: typed into a live tmux session, or its ended session resumed
/// on it.
@MainActor
@Suite struct SendBackTests {
    let temp: TempStore
    let launcher = FakeLauncher()
    let coordinator: ExecutionCoordinator

    init() throws {
        temp = try TempStore()
        coordinator = ExecutionCoordinator(store: temp.store, launcher: launcher, prChecker: FakePRChecker())
        coordinator.trustCheck = { _ in true }
    }

    var store: FeatureStore { temp.store }

    /// A feature that ran once and is now in review, sent back by the user (the status change comes first).
    func sentBack(note: String) async throws -> (Int64, Project) {
        let p = try store.addProject(
            Project(name: "Alpha", repoPath: temp.dir.appendingPathComponent("Alpha").path, doneKind: .pr))
        let id = try store.createFeature(projectId: p.id!, title: "Thing", status: .ready).id!
        try await coordinator.execute(featureId: id)
        try store.updateFeature(
            id: id, FeatureChange(status: .review, branch: "b", prUrl: "https://github.com/o/r/pull/1"), author: "claude")
        try store.updateFeature(
            id: id, FeatureChange(status: .inProgress, statusNote: "changes requested: \(note)"), author: "user")
        return (id, p)
    }

    @Test func aLiveTmuxSessionHasThePromptTypedIn() async throws {
        await launcher.useTmuxIds()
        let (id, p) = try await sentBack(note: "Rebase onto main")
        let delivery = try await coordinator.deliverSendBack(featureId: id, note: "Rebase onto main")

        #expect(delivery == .typed)
        let sent = await launcher.sent
        #expect(sent.map(\.terminalId) == ["foreman-1"])
        let feature = try #require(try store.feature(id: id))
        #expect(sent.first?.text == ClaudeCommand.sendBackPrompt(feature: feature, project: p, note: "Rebase onto main"))
        #expect(try store.runs(featureId: id).count == 1)
        #expect(await launcher.openCalls.count == 1)
    }

    @Test func anEndedSessionIsResumedOnThePrompt() async throws {
        await launcher.useTmuxIds()
        let (id, p) = try await sentBack(note: "Fix the\nflaky test")
        await launcher.close("foreman-1")

        let delivery = try await coordinator.deliverSendBack(featureId: id, note: "Fix the\nflaky test")

        #expect(delivery == .resumed)
        #expect(await launcher.sent.isEmpty)
        let runs = try store.runs(featureId: id)
        #expect(runs.count == 2)
        #expect(runs[1].sessionId == runs[0].sessionId)
        let spec = try #require(await launcher.openCalls.last?.specs.first)
        let feature = try #require(try store.feature(id: id))
        let prompt = ClaudeCommand.sendBackPrompt(feature: feature, project: p, note: "Fix the\nflaky test")
        #expect(prompt.contains("for changes: Fix the flaky test. Make the changes"))
        #expect(spec.commandLine.hasSuffix("--resume \(runs[0].sessionId) \(ClaudeCommand.shellQuote(prompt))"))
        #expect(coordinator.isLive(featureId: id))
    }

    /// Liveness is checked afresh: a session that ended since the last poll is resumed, not typed into.
    @Test func livenessIsCheckedBeforeDelivering() async throws {
        await launcher.useTmuxIds()
        let (id, _) = try await sentBack(note: "x")
        #expect(coordinator.isLive(featureId: id))
        await launcher.close("foreman-1")  // No poll since.
        #expect(try await coordinator.deliverSendBack(featureId: id, note: "x") == .resumed)
        #expect(await launcher.sent.isEmpty)
    }

    @Test func aGhosttyTabIsOnlyReported() async throws {
        let (id, _) = try await sentBack(note: "x")
        #expect(try await coordinator.deliverSendBack(featureId: id, note: "x") == .ghosttyTab)
        #expect(await launcher.sent.isEmpty)
        #expect(try store.runs(featureId: id).count == 1)
    }

    @Test func aFeatureThatNeverRanHasNoSessionToTell() async throws {
        let p = try store.addProject(Project(name: "Beta", repoPath: temp.dir.appendingPathComponent("Beta").path))
        let id = try store.createFeature(projectId: p.id!, title: "Never ran", status: .inProgress).id!
        #expect(try await coordinator.deliverSendBack(featureId: id, note: "x") == .noSession)
        #expect(await launcher.openCalls.isEmpty)
    }

    @Test func thePromptNamesTheNoteAndHowToFinish() {
        let feature = Feature(id: 7, projectId: 1, title: "T")
        let pr = Project(id: 1, name: "P", repoPath: "/r", doneKind: .pr)
        #expect(ClaudeCommand.sendBackPrompt(feature: feature, project: pr, note: "  Rebase\u{1B}[2J onto\n\nmain ")
            == "Foreman feature #7 was sent back from review for changes: Rebase [2J onto main."
            + " Make the changes and log them with add_note, then finish again: "
            + ClaudeCommand.doneInstruction(.pr))
        let manual = Project(id: 1, name: "P", repoPath: "/r", doneKind: .manual)
        #expect(ClaudeCommand.sendBackPrompt(feature: feature, project: manual, note: " ").hasPrefix(
            "Foreman feature #7 was sent back from review for changes (no note: get_feature and the PR's checks and"
                + " comments say what)."))
    }
}
