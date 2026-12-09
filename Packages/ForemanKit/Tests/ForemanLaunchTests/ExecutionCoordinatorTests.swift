import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

@MainActor
@Suite struct ExecutionCoordinatorTests {
    let temp: TempStore
    let launcher = FakeLauncher()
    let prs = FakePRChecker()
    let coordinator: ExecutionCoordinator

    init() throws {
        temp = try TempStore()
        coordinator = ExecutionCoordinator(store: temp.store, launcher: launcher, prChecker: prs)
    }

    var store: FeatureStore { temp.store }

    func project(_ name: String, worktree: Bool = true, cap: Int = 4) throws -> Project {
        try store.addProject(
            Project(name: name, repoPath: temp.dir.appendingPathComponent(name).path, useWorktree: worktree, maxParallel: cap))
    }

    @Test func singleExecuteCreatesRunSetsStatusAndStoresTerminal() async throws {
        let p = try project("Alpha", worktree: true)
        let f = try store.createFeature(projectId: p.id!, title: "Add dark mode", status: .ready)

        try await coordinator.execute(featureId: f.id!)

        let calls = await launcher.openCalls
        #expect(calls.count == 1)
        #expect(calls[0].newWindow == false)
        let spec = try #require(calls[0].specs.first)
        #expect(spec.workingDirectory == p.repoPath)
        #expect(spec.environment["FOREMAN_DB"] == store.path)

        let runs = try store.runs(featureId: f.id!)
        #expect(runs.count == 1)
        #expect(runs[0].ghosttyTerminalId == "term-1")
        #expect(runs[0].sessionId == spec.environment["FOREMAN_SESSION_ID"])
        #expect(runs[0].sessionId == runs[0].sessionId.lowercased())
        #expect(runs[0].worktreeName == "feat-\(f.id!)-add-dark-mode")
        #expect(runs[0].workingDirectory == p.repoPath)
        #expect(spec.commandLine.contains("--session-id \(runs[0].sessionId)"))

        let updated = try #require(try store.feature(id: f.id!))
        #expect(updated.status == .inProgress)
        let notes = try store.notes(featureId: f.id!)
        #expect(notes.map(\.kind) == [.status])
        #expect(notes[0].author == "foreman")
        #expect(coordinator.isLive(featureId: f.id!))
    }

    @Test func executeLeavesReviewStatusAloneAndSkipsWorktreeWhenOff() async throws {
        let p = try project("Beta", worktree: false)
        let f = try store.createFeature(projectId: p.id!, title: "Polish", status: .review)
        try await coordinator.execute(featureId: f.id!)
        #expect(try store.feature(id: f.id!)?.status == .review)
        let run = try #require(try store.runs(featureId: f.id!).first)
        #expect(run.worktreeName == nil)
        #expect(await !launcher.openCalls[0].specs[0].commandLine.contains("--worktree"))
    }

    @Test func launchFailureKeepsRunAndNotes() async throws {
        let p = try project("Alpha")
        let f = try store.createFeature(projectId: p.id!, title: "Thing", status: .idea)
        await launcher.setFailure(.notAuthorized)

        await #expect(throws: LaunchError.notAuthorized) { try await coordinator.execute(featureId: f.id!) }

        let runs = try store.runs(featureId: f.id!)
        #expect(runs.count == 1)
        #expect(runs[0].ghosttyTerminalId == nil)
        let notes = try store.notes(featureId: f.id!)
        #expect(notes.map(\.kind) == [.status, .note])
        #expect(notes[1].author == "foreman")
        #expect(notes[1].body.contains("failed"))
        #expect(!coordinator.isLive(featureId: f.id!))
    }

    @Test func bulkExecuteOpensOneWindowAndQueuesTheRest() async throws {
        let alpha = try project("Alpha", cap: 2)
        let beta = try project("Beta", cap: 1)
        let ids = try [
            store.createFeature(projectId: alpha.id!, title: "A1", status: .ready),
            store.createFeature(projectId: beta.id!, title: "B1", status: .ready),
            store.createFeature(projectId: alpha.id!, title: "A2", status: .ready),
            store.createFeature(projectId: alpha.id!, title: "A3", status: .ready),
            store.createFeature(projectId: beta.id!, title: "B2", status: .ready),
            store.createFeature(projectId: beta.id!, title: "Done", status: .done),
        ].map { $0.id! }

        let plan = try coordinator.plan(featureIds: ids)
        #expect(plan.toStart.map(\.id) == [ids[0], ids[1], ids[2]])
        #expect(plan.toQueue.map(\.id) == [ids[3], ids[4]])
        #expect(plan.skipped.map(\.feature.id) == [ids[5]])

        try await coordinator.execute(plan)
        let calls = await launcher.openCalls
        #expect(calls.count == 1)
        #expect(calls[0].newWindow)
        #expect(calls[0].specs.map(\.featureId) == [ids[0], ids[1], ids[2]])
        #expect(coordinator.queue == [ids[3], ids[4]])
        for id in ids[0...2] {
            #expect(coordinator.isLive(featureId: id))
            #expect(try store.feature(id: id)?.status == .inProgress)
        }

        // Planning again skips what is running or queued.
        let again = try coordinator.plan(featureIds: ids)
        #expect(again.toStart.isEmpty)
        #expect(Set(again.skipped.map(\.reason)) == [.alreadyRunning, .alreadyQueued, .closed(.done)])
    }

    @Test func partialLaunchFailureKeepsTheOpenedTabs() async throws {
        let p = try project("Alpha")
        let ids = try (1...3).map { try store.createFeature(projectId: p.id!, title: "F\($0)", status: .ready).id! }
        await launcher.setFailure(.script(message: "boom", code: -1), after: 1)
        let plan = try coordinator.plan(featureIds: ids)
        await #expect(throws: LaunchError.script(message: "boom", code: -1)) { try await coordinator.execute(plan) }
        #expect(coordinator.isLive(featureId: ids[0]))
        #expect(try store.runs(featureId: ids[0]).first?.ghosttyTerminalId == "term-1")
        #expect(try store.notes(featureId: ids[0]).allSatisfy { $0.kind == .status })
        for id in ids[1...] {
            #expect(try store.notes(featureId: id).last?.body.contains("boom") == true)
        }
    }

    @Test func queueDrainsWhenATerminalCloses() async throws {
        let p = try project("Alpha", cap: 1)
        let ids = try (1...3).map { try store.createFeature(projectId: p.id!, title: "F\($0)", status: .ready).id! }
        try await coordinator.execute(try coordinator.plan(featureIds: ids))
        #expect(coordinator.queue == [ids[1], ids[2]])

        // Nothing frees: nothing starts.
        await coordinator.refreshLiveness()
        #expect(coordinator.queue == [ids[1], ids[2]])
        #expect(await launcher.openCalls.count == 1)

        // The first tab closes: the next queued feature starts in a single tab.
        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        #expect(!coordinator.isLive(featureId: ids[0]))
        #expect(coordinator.queue == [ids[2]])
        let calls = await launcher.openCalls
        #expect(calls.count == 2)
        #expect(calls[1].newWindow == false)
        #expect(calls[1].specs.map(\.featureId) == [ids[1]])
        #expect(coordinator.isLive(featureId: ids[1]))

        // The running feature reaches review: its slot frees though the terminal stays open.
        try store.updateFeature(id: ids[1], FeatureChange(status: .review, prUrl: "https://x/pull/1"), author: "claude")
        await coordinator.refreshLiveness()
        #expect(coordinator.queue.isEmpty)
        #expect(await launcher.openCalls.count == 3)
    }

    @Test func queueDropsClosedFeatures() async throws {
        let p = try project("Alpha", cap: 1)
        let ids = try (1...2).map { try store.createFeature(projectId: p.id!, title: "F\($0)", status: .ready).id! }
        try await coordinator.execute(try coordinator.plan(featureIds: ids))
        try store.updateFeature(id: ids[1], FeatureChange(status: .dropped), author: "user")
        await coordinator.refreshLiveness()
        #expect(coordinator.queue.isEmpty)
        #expect(await launcher.openCalls.count == 1)
    }

    @Test func resumeAndFocus() async throws {
        let p = try project("Alpha")
        let f = try store.createFeature(projectId: p.id!, title: "Thing", status: .ready).id!
        await #expect(throws: CoordinatorError.noRun(featureId: f)) { try await coordinator.resume(featureId: f) }
        await #expect(throws: CoordinatorError.notLive(featureId: f)) { try await coordinator.focus(featureId: f) }

        try await coordinator.execute(featureId: f)
        try await coordinator.focus(featureId: f)
        #expect(await launcher.focused == ["term-1"])

        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        try await coordinator.resume(featureId: f)
        let runs = try store.runs(featureId: f)
        #expect(runs.count == 2)
        #expect(runs[1].sessionId == runs[0].sessionId)
        #expect(runs[1].ghosttyTerminalId == "term-2")
        let spec = try #require(await launcher.openCalls.last?.specs.first)
        #expect(spec.commandLine.contains("--resume \(runs[0].sessionId)"))
        #expect(coordinator.isLive(featureId: f))
    }

    @Test func prRefreshMergedMovesToDoneClosedNotesOnce() async throws {
        let p = try project("Alpha")
        let merged = try store.createFeature(projectId: p.id!, title: "M", status: .inProgress).id!
        let closed = try store.createFeature(projectId: p.id!, title: "C", status: .inProgress).id!
        let open = try store.createFeature(projectId: p.id!, title: "O", status: .inProgress).id!
        let broken = try store.createFeature(projectId: p.id!, title: "B", status: .inProgress).id!
        for (id, url) in [(merged, "https://x/pull/1"), (closed, "https://x/pull/2"), (open, "https://x/pull/3"),
                          (broken, "https://x/pull/4")] {
            try store.updateFeature(id: id, FeatureChange(status: .review, prUrl: url), author: "claude")
        }
        await prs.set("https://x/pull/1", .merged)
        await prs.set("https://x/pull/2", .closed)
        await prs.set("https://x/pull/3", .open)

        await coordinator.refreshPRStates()
        await coordinator.refreshPRStates()

        let m = try #require(try store.feature(id: merged))
        #expect(m.status == .done)
        #expect(m.prState == .merged)
        #expect(try store.notes(featureId: merged).last?.author == "foreman")

        let c = try #require(try store.feature(id: closed))
        #expect(c.status == .review)
        #expect(c.prState == .closed)
        #expect(try store.notes(featureId: closed).filter { $0.body.contains("closed without merging") }.count == 1)

        #expect(try store.feature(id: open)?.prState == .open)
        #expect(coordinator.lastError?.contains("#\(broken)") == true)
        // The merged one left review, so the second pass asked about three PRs only (closed, open, broken).
        #expect(await prs.asked.count == 4 + 3)
    }

    @Test func backgroundRefreshStopsWhenCancelled() async throws {
        let p = try project("Alpha", cap: 1)
        let ids = try (1...2).map { try store.createFeature(projectId: p.id!, title: "F\($0)", status: .ready).id! }
        try await coordinator.execute(try coordinator.plan(featureIds: ids))
        await launcher.close("term-1")
        let task = Task { await coordinator.runBackgroundRefresh(liveness: .milliseconds(10), prs: .seconds(60)) }
        for _ in 0..<200 where !coordinator.queue.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await task.value
        #expect(coordinator.queue.isEmpty)
        #expect(coordinator.isLive(featureId: ids[1]))
    }
}
