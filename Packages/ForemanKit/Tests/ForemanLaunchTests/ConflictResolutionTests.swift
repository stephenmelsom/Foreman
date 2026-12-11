import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

/// `refreshPRStates` sends a feature whose PR newly conflicts back to In Progress and tells its own session to rebase
/// and resolve, within the project's `maxParallel`.
@MainActor
@Suite struct ConflictResolutionTests {
    let temp: TempStore
    let launcher = FakeLauncher()
    let prs = FakePRChecker()
    let coordinator: ExecutionCoordinator
    var events: [CoordinatorEvent] { recorder.events }
    let recorder = EventRecorder()

    init() async throws {
        temp = try TempStore()
        coordinator = ExecutionCoordinator(store: temp.store, launcher: launcher, prChecker: prs)
        coordinator.trustCheck = { _ in true }
        let recorder = recorder
        coordinator.onEvent = { recorder.events.append($0) }
        await launcher.useTmuxIds()
    }

    var store: FeatureStore { temp.store }

    func project(
        _ name: String = "Alpha", cap: Int = 4, resolveConflicts: Bool = true, sendBackOnFailure: Bool = false
    ) throws -> Project {
        try store.addProject(
            Project(
                name: name, repoPath: temp.dir.appendingPathComponent(name).path, maxParallel: cap,
                sendBackOnFailure: sendBackOnFailure, resolveConflicts: resolveConflicts))
    }

    func url(_ id: Int64) -> String { "https://github.com/o/r/pull/\(id)" }

    /// A feature that ran, opened a PR and reached review. Its session is still open unless `ended`.
    func inReview(_ project: Project, title: String = "Thing", ended: Bool = true) async throws -> Int64 {
        let id = try store.createFeature(projectId: project.id!, title: title, status: .ready).id!
        try await coordinator.execute(featureId: id)
        try store.updateFeature(
            id: id, FeatureChange(status: .review, branch: "b\(id)", prUrl: url(id)), author: "claude")
        await prs.set(url(id), PRStatus(state: .open, checks: .passing, conflicting: false, baseBranch: "main"))
        await coordinator.refreshPRStates()
        if ended, let terminal = try store.runs(featureId: id).last?.ghosttyTerminalId {
            await launcher.close(terminal)
            await coordinator.refreshLiveness()
        }
        return id
    }

    func conflict(_ id: Int64) async {
        await prs.set(url(id), PRStatus(state: .open, checks: .passing, conflicting: true, baseBranch: "main"))
    }

    func foremanNotes(_ id: Int64) throws -> [Note] {
        try store.notes(featureId: id).filter { $0.author == "foreman" }
    }

    @Test func aNewConflictSendsBackAndResumesTheSession() async throws {
        let p = try project()
        let id = try await inReview(p)
        await conflict(id)
        await coordinator.refreshPRStates()

        let feature = try #require(try store.feature(id: id))
        #expect(feature.status == .inProgress)
        #expect(feature.prConflicting == true)
        #expect(try foremanNotes(id).last?.body.contains("changes requested: Rebase onto main and resolve conflicts") == true)
        let runs = try store.runs(featureId: id)
        #expect(runs.count == 2)
        #expect(runs[1].sessionId == runs[0].sessionId)
        let prompt = ClaudeCommand.sendBackPrompt(
            feature: feature, project: p, note: "Rebase onto main and resolve conflicts")
        let spec = try #require(await launcher.openCalls.last?.specs.first)
        #expect(spec.commandLine.hasSuffix("--resume \(runs[0].sessionId) \(ClaudeCommand.shellQuote(prompt))"))
        #expect(events == [.conflictSentBack(featureId: id)])
        #expect(coordinator.lastError == nil)
    }

    @Test func aLiveSessionHasThePromptTypedIn() async throws {
        let id = try await inReview(try project(), ended: false)
        await conflict(id)
        await coordinator.refreshPRStates()

        #expect(try store.feature(id: id)?.status == .inProgress)
        let sent = await launcher.sent
        #expect(sent.count == 1)
        #expect(sent.first?.text.contains("Rebase onto main and resolve conflicts") == true)
        #expect(try store.runs(featureId: id).count == 1)
    }

    /// The conflict is known while the session works on it, so coming back to review still conflicting (or a poll
    /// meanwhile) sends nothing back again; resolved, a later conflict does.
    @Test func onlyATransitionSendsBack() async throws {
        let id = try await inReview(try project())
        await conflict(id)
        await coordinator.refreshPRStates()
        await coordinator.refreshPRStates()  // In progress, still conflicting.
        #expect(try store.runs(featureId: id).count == 2)

        try store.updateFeature(id: id, FeatureChange(status: .review), author: "claude")
        await coordinator.refreshPRStates()  // Back in review, still conflicting.
        #expect(try store.feature(id: id)?.status == .review)
        #expect(try store.runs(featureId: id).count == 2)

        // GitHub hasn't worked it out after a push: nothing changes.
        await prs.set(url(id), PRStatus(state: .open, checks: .passing, conflicting: nil, baseBranch: "main"))
        await coordinator.refreshPRStates()
        #expect(try store.feature(id: id)?.prConflicting == true)

        let notesBefore = try foremanNotes(id).count
        await prs.set(url(id), PRStatus(state: .open, checks: .passing, conflicting: false, baseBranch: "main"))
        await coordinator.refreshPRStates()
        #expect(try store.feature(id: id)?.prConflicting == false)
        #expect(try foremanNotes(id).count == notesBefore)

        // The resumed session is still open this time: the prompt is typed into it.
        await conflict(id)
        await coordinator.refreshPRStates()
        #expect(try store.feature(id: id)?.status == .inProgress)
        #expect(try store.runs(featureId: id).count == 2)
        #expect(await launcher.sent.count == 1)
        #expect(events == [.conflictSentBack(featureId: id), .conflictSentBack(featureId: id)])
    }

    @Test func unknownAfterInReviewIsNotAConflict() async throws {
        let id = try await inReview(try project())
        await prs.set(url(id), PRStatus(state: .open, checks: .passing, conflicting: nil, baseBranch: "main"))
        await coordinator.refreshPRStates()
        #expect(try store.feature(id: id)?.status == .review)
        #expect(try store.feature(id: id)?.prConflicting == false)
    }

    @Test func turnedOffItIsOnlyNoted() async throws {
        let id = try await inReview(try project(resolveConflicts: false))
        await conflict(id)
        await coordinator.refreshPRStates()
        await coordinator.refreshPRStates()

        #expect(try store.feature(id: id)?.status == .review)
        #expect(try store.feature(id: id)?.prConflicting == true)
        let notes = try foremanNotes(id).filter { $0.kind == .note }
        #expect(notes.map(\.body) == ["the pull request conflicts with main (\(url(id)))"])
        #expect(try store.runs(featureId: id).count == 1)
        #expect(events.isEmpty)
    }

    /// Projects start with it on.
    @Test func onByDefault() throws {
        let p = try store.addProject(Project(name: "Def", repoPath: temp.dir.appendingPathComponent("Def").path))
        #expect(try store.project(id: p.id!)?.resolveConflicts == true)
    }

    @Test func inProgressIsLeftAlone() async throws {
        let p = try project()
        let id = try store.createFeature(projectId: p.id!, title: "Working", status: .ready).id!
        try await coordinator.execute(featureId: id)
        try store.updateFeature(id: id, FeatureChange(branch: "b", prUrl: url(id)), author: "claude")
        await conflict(id)
        await coordinator.refreshPRStates()
        #expect(try store.feature(id: id)?.prConflicting == nil)
        #expect(await launcher.sent.isEmpty)
        #expect(try store.runs(featureId: id).count == 1)
    }

    /// Automatic send-backs for failing checks are delivered the same way now.
    @Test func failingChecksSendBackResumesTooButIsNoConflictEvent() async throws {
        let id = try await inReview(try project(sendBackOnFailure: true))
        await prs.set(
            url(id),
            PRStatus(state: .open, checks: .failing, conflicting: false, failingChecks: ["CI / test"], baseBranch: "main"))
        await coordinator.refreshPRStates()
        #expect(try store.feature(id: id)?.status == .inProgress)
        #expect(try store.runs(featureId: id).count == 2)
        let spec = try #require(await launcher.openCalls.last?.specs.first)
        #expect(spec.commandLine.contains("CI checks failing: CI / test"))
        #expect(events.isEmpty)
    }

    /// Conflicts and failing checks at once: one send-back naming both.
    @Test func bothProblemsAtOnce() async throws {
        let id = try await inReview(try project())
        await prs.set(
            url(id),
            PRStatus(state: .open, checks: .failing, conflicting: true, failingChecks: ["CI / test"], baseBranch: "main"))
        await coordinator.refreshPRStates()
        let status = try #require(try foremanNotes(id).last)
        #expect(status.body.contains("Rebase onto main and resolve conflicts; CI checks failing: CI / test"))
        #expect(try store.runs(featureId: id).count == 2)
    }

    /// One merge often leaves several PRs conflicting: they resume within the project's cap, the rest queue.
    @Test func manyConflictsRespectTheCap() async throws {
        let p = try project(cap: 1)
        let a = try await inReview(p, title: "A")
        let b = try await inReview(p, title: "B")
        let c = try await inReview(p, title: "C")
        for id in [a, b, c] { await conflict(id) }
        await coordinator.refreshPRStates()

        #expect(try store.runs(featureId: a).count == 2)
        #expect(try store.runs(featureId: b).count == 1)
        #expect(try store.runs(featureId: c).count == 1)
        #expect(coordinator.queue == [b, c])
        #expect(coordinator.queuedPrompts[b]?.contains("Rebase onto main") == true)
        #expect(!coordinator.isStalled(try #require(try store.feature(id: b))))

        // A's session ends: B resumes its own session on the prompt.
        let aTerminal = try #require(try store.runs(featureId: a).last?.ghosttyTerminalId)
        await launcher.close(aTerminal)
        await coordinator.refreshLiveness()
        let bRuns = try store.runs(featureId: b)
        #expect(bRuns.count == 2)
        #expect(bRuns[1].sessionId == bRuns[0].sessionId)
        let spec = try #require(await launcher.openCalls.last?.specs.first)
        #expect(spec.commandLine.contains("--resume \(bRuns[0].sessionId) "))
        #expect(spec.commandLine.contains("Rebase onto main and resolve conflicts"))
        #expect(coordinator.queue == [c])
        #expect(try store.runs(featureId: c).count == 1)
        #expect(events == [
            .conflictSentBack(featureId: a), .conflictSentBack(featureId: b), .conflictSentBack(featureId: c),
            .sessionEnded(featureId: a), .queuedFeatureStarted(featureId: b),
        ])
    }

    /// Other projects' slots don't matter.
    @Test func theCapIsPerProject() async throws {
        let a = try await inReview(try project("Alpha", cap: 1))
        let b = try await inReview(try project("Beta", cap: 1))
        for id in [a, b] { await conflict(id) }
        await coordinator.refreshPRStates()
        #expect(try store.runs(featureId: a).count == 2)
        #expect(try store.runs(featureId: b).count == 2)
        #expect(coordinator.queue.isEmpty)
    }

    /// A queued send-back resumes work already under way: a blocker added since doesn't hold it.
    @Test func dependenciesDontHoldASendBack() async throws {
        let p = try project(cap: 1)
        let a = try await inReview(p, title: "A")
        let b = try await inReview(p, title: "B")
        let later = try store.createFeature(projectId: p.id!, title: "Later", status: .idea).id!
        try store.addDependency(featureId: b, blockedBy: later, author: "user")
        for id in [a, b] { await conflict(id) }
        await coordinator.refreshPRStates()
        #expect(coordinator.queue == [b])

        let aTerminal = try #require(try store.runs(featureId: a).last?.ghosttyTerminalId)
        await launcher.close(aTerminal)
        await coordinator.refreshLiveness()
        #expect(coordinator.queue.isEmpty)
        #expect(try store.runs(featureId: b).count == 2)
    }
}

@MainActor
final class EventRecorder {
    var events: [CoordinatorEvent] = []
}
