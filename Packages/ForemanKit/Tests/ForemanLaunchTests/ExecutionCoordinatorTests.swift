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
        coordinator.trustCheck = { _ in true }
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
        pollEvery(liveness: .milliseconds(10), prs: .seconds(60))
        let task = Task { await coordinator.runBackgroundRefresh() }
        for _ in 0..<200 where !coordinator.queue.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await task.value
        #expect(coordinator.queue.isEmpty)
        #expect(coordinator.isLive(featureId: ids[1]))
    }

    /// Polls at these intervals (merges and usage hourly), checking them every 5 ms.
    func pollEvery(
        liveness: Duration = .seconds(3600), prs: Duration = .seconds(3600), merges: Duration = .seconds(3600),
        usage: Duration = .seconds(3600)
    ) {
        coordinator.refreshTick = .milliseconds(5)
        coordinator.refreshIntervals = { RefreshIntervals(liveness: liveness, prs: prs, merges: merges, usage: usage) }
    }

    func reviewFeature() throws -> Int64 {
        let p = try project("Alpha")
        let id = try store.createFeature(projectId: p.id!, title: "R", status: .inProgress).id!
        try store.updateFeature(id: id, FeatureChange(status: .review, prUrl: "https://x/pull/1"), author: "claude")
        return id
    }

    @Test func backgroundRefreshReadsChangedIntervalsWithoutRestarting() async throws {
        _ = try reviewFeature()
        var prInterval = Duration.seconds(3600)
        coordinator.refreshTick = .milliseconds(5)
        coordinator.refreshIntervals = {
            RefreshIntervals(liveness: .seconds(3600), prs: prInterval, merges: .seconds(3600), usage: .seconds(3600))
        }
        let task = Task { await coordinator.runBackgroundRefresh() }
        try await waitUntil { await prs.asked.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await prs.asked.count == 1)

        // Shortened mid-wait: the running loop picks it up, counting from its last run.
        prInterval = .milliseconds(10)
        try await waitUntil { await prs.asked.count >= 3 }

        prInterval = .seconds(3600)
        let settled = await prs.asked.count
        try await Task.sleep(for: .milliseconds(50))
        #expect(await prs.asked.count <= settled + 1)
        task.cancel()
        await task.value
    }

    @Test func refreshNowRunsALoopOnceAtItsNextTick() async throws {
        _ = try reviewFeature()
        pollEvery()
        let task = Task { await coordinator.runBackgroundRefresh() }
        try await waitUntil { await prs.asked.count == 1 }

        coordinator.refreshNow(.prs)
        try await waitUntil { await prs.asked.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await prs.asked.count == 2)
        task.cancel()
        await task.value
    }

    @Test func refreshIntervalsClampToTheirRanges() {
        #expect(RefreshIntervals.defaults.clamped() == .defaults)
        let low = RefreshIntervals(liveness: .zero, prs: .seconds(1), merges: .seconds(1), usage: .milliseconds(1))
        #expect(
            low.clamped()
                == RefreshIntervals(liveness: .seconds(1), prs: .seconds(60), merges: .seconds(5), usage: .seconds(5)))
        let high = RefreshIntervals(
            liveness: .seconds(1_000), prs: .seconds(100_000), merges: .seconds(1_000), usage: .seconds(100_000))
        #expect(
            high.clamped()
                == RefreshIntervals(
                    liveness: .seconds(60), prs: .seconds(3600), merges: .seconds(300), usage: .seconds(600)))
    }

    // MARK: - Review fixes

    /// Finding 6: while a bulk launch is in flight its features hold their slots, and the queue doesn't drain.
    @Test func queueDoesNotDrainWhileALaunchIsInFlight() async throws {
        let p = try project("Alpha", cap: 2)
        let ids = try (1...4).map { try store.createFeature(projectId: p.id!, title: "F\($0)", status: .ready).id! }
        let plan = try coordinator.plan(featureIds: ids)
        #expect(plan.toStart.map(\.id) == [ids[0], ids[1]])

        await launcher.holdOpens()
        let bulk = Task { try await coordinator.execute(plan) }
        try await waitUntil { await launcher.openCalls.count == 1 }
        #expect(coordinator.starting == [ids[0], ids[1]])
        #expect(coordinator.isStarting(featureId: ids[0]))
        #expect(coordinator.queue == [ids[2], ids[3]])

        // The runs exist but have no terminal yet: without `starting` they'd look free.
        await coordinator.refreshLiveness()
        #expect(await launcher.openCalls.count == 1)
        #expect(coordinator.queue == [ids[2], ids[3]])
        // Planning sees them as running and the project as full.
        let again = try coordinator.plan(featureIds: ids)
        #expect(again.toStart.isEmpty)
        #expect(again.skipped.filter { $0.reason == .alreadyRunning }.map(\.feature.id) == [ids[0], ids[1]])

        await launcher.releaseOpens()
        try await bulk.value
        #expect(coordinator.starting.isEmpty)
        await coordinator.refreshLiveness()
        #expect(await launcher.openCalls.count == 1)
        #expect(coordinator.queue == [ids[2], ids[3]])
    }

    /// Finding 6: a liveness poll that started before a launch finished must not forget the new terminal.
    @Test func staleLivenessAnswerDoesNotFreeASlot() async throws {
        let p = try project("Alpha", cap: 1)
        let a = try store.createFeature(projectId: p.id!, title: "A", status: .ready).id!
        let b = try store.createFeature(projectId: p.id!, title: "B", status: .ready).id!
        let c = try store.createFeature(projectId: p.id!, title: "C", status: .ready).id!
        try await coordinator.execute(try coordinator.plan(featureIds: [a, b]))
        #expect(coordinator.queue == [b])
        await launcher.close("term-1")

        // Ghostty answers "no terminals"; the answer arrives only after C has opened in the meantime.
        await launcher.holdLiveIds()
        let poll = Task { await coordinator.refreshLiveness() }
        try await waitUntil { await launcher.liveIdCalls == 1 }
        try await coordinator.execute(featureId: c)
        await launcher.releaseLiveIds()
        await poll.value

        #expect(coordinator.isLive(featureId: c))
        #expect(coordinator.queue == [b])
        #expect(await launcher.openCalls.count == 2)
    }

    /// Finding 7: the drain re-checks each queued feature just before starting it.
    @Test func drainRereadsTheQueueAndEachFeature() async throws {
        let p = try project("Alpha", cap: 2)
        let ids = try (1...5).map { try store.createFeature(projectId: p.id!, title: "F\($0)", status: .ready).id! }
        try await coordinator.execute(try coordinator.plan(featureIds: ids))
        #expect(coordinator.queue == [ids[2], ids[3], ids[4]])
        await launcher.close("term-1")
        await launcher.close("term-2")

        await launcher.holdOpens()
        let drain = Task { await coordinator.refreshLiveness() }
        try await waitUntil { await launcher.openCalls.count == 2 }
        #expect(await launcher.openCalls[1].specs.map(\.featureId) == [ids[2]])
        // Meanwhile the user removes F4 from the queue and drops F5.
        coordinator.removeFromQueue(featureId: ids[3])
        try store.updateFeature(id: ids[4], FeatureChange(status: .dropped), author: "user")
        await launcher.releaseOpens()
        await drain.value

        #expect(await launcher.openCalls.count == 2)
        #expect(coordinator.queue.isEmpty)
        #expect(try store.runs(featureId: ids[3]).isEmpty)
        #expect(try store.runs(featureId: ids[4]).isEmpty)
    }

    /// Finding 7: a queued feature that reached review, or is live, leaves the queue without starting.
    @Test func drainDropsReviewAndLiveFeatures() async throws {
        let p = try project("Alpha", cap: 1)
        let ids = try (1...3).map { try store.createFeature(projectId: p.id!, title: "F\($0)", status: .ready).id! }
        try await coordinator.execute(try coordinator.plan(featureIds: ids))
        #expect(coordinator.queue == [ids[1], ids[2]])
        try store.updateFeature(id: ids[1], FeatureChange(status: .review, prUrl: "https://x/pull/9"), author: "claude")
        try store.updateFeature(id: ids[2], FeatureChange(status: .review, prUrl: "https://x/pull/8"), author: "claude")
        await coordinator.refreshLiveness()
        #expect(coordinator.queue.isEmpty)
        #expect(await launcher.openCalls.count == 1)
    }

    /// A bulk Execute of a chain: the dependent waits in the queue, holding no slot, through its blocker's review, and
    /// starts on the first drain after the blocker is done.
    @Test func aQueuedDependentStartsOnceItsBlockerIsDone() async throws {
        let p = try project("Alpha", cap: 2)
        let schema = try store.createFeature(projectId: p.id!, title: "Schema", status: .ready).id!
        let api = try store.createFeature(projectId: p.id!, title: "API", status: .ready, blockedBy: [schema]).id!
        let other = try store.createFeature(projectId: p.id!, title: "Other", status: .ready).id!
        let log = recordEvents()

        let plan = try coordinator.plan(featureIds: [api, schema, other])
        #expect(plan.toStart.map(\.id) == [schema, other])
        #expect(plan.waitingOn == [api: [schema]])
        try await coordinator.execute(plan)
        #expect(coordinator.queue == [api])

        // Other's session ends: a slot is free, but API still waits.
        await launcher.close("term-2")
        await coordinator.refreshLiveness()
        #expect(coordinator.queue == [api])
        try store.updateFeature(id: schema, FeatureChange(status: .review, prUrl: "https://x/pull/1"), author: "claude")
        await coordinator.refreshLiveness()
        #expect(coordinator.queue == [api], "review doesn't clear a blocker")
        #expect(try store.runs(featureId: api).isEmpty)

        try store.updateFeature(id: schema, FeatureChange(status: .done), author: "foreman", enforceContract: false)
        await coordinator.refreshLiveness()
        #expect(coordinator.queue.isEmpty)
        #expect(try store.runs(featureId: api).count == 1)
        #expect(try store.feature(id: api)?.status == .inProgress)
        #expect(log.events.contains(.queuedFeatureStarted(featureId: api)))
    }

    @Test func aDroppedBlockerTakesItsDependentOutOfTheQueue() async throws {
        let p = try project("Alpha")
        let blocker = try store.createFeature(projectId: p.id!, title: "Blocker", status: .ready).id!
        let dependent = try store.createFeature(
            projectId: p.id!, title: "Dependent", status: .ready, blockedBy: [blocker]).id!
        let log = recordEvents()
        try await coordinator.execute(try coordinator.plan(featureIds: [dependent]))
        #expect(coordinator.queue == [dependent])

        try store.updateFeature(id: blocker, FeatureChange(status: .dropped), author: "user")
        await coordinator.refreshLiveness()
        #expect(coordinator.queue.isEmpty)
        #expect(try store.runs(featureId: dependent).isEmpty)
        #expect(log.events == [
            .launchFailed(featureId: dependent, reason: "It is blocked by #\(blocker), which was dropped.")
        ])
    }

    /// Finding 8: single Execute refuses live, starting and closed features; a double click starts once.
    @Test func singleExecuteGuards() async throws {
        let p = try project("Alpha", cap: 1)
        let f = try store.createFeature(projectId: p.id!, title: "Thing", status: .ready).id!
        let done = try store.createFeature(projectId: p.id!, title: "Old", status: .ready).id!
        try store.updateFeature(id: done, FeatureChange(status: .dropped), author: "user")

        await #expect(throws: CoordinatorError.closed(featureId: done, status: .dropped)) {
            try await coordinator.execute(featureId: done)
        }
        #expect(try store.runs(featureId: done).isEmpty)

        await launcher.holdOpens()
        let first = Task { try await coordinator.execute(featureId: f) }
        try await waitUntil { await launcher.openCalls.count == 1 }
        await #expect(throws: CoordinatorError.alreadyRunning(featureId: f)) { try await coordinator.execute(featureId: f) }
        await #expect(throws: CoordinatorError.alreadyRunning(featureId: f)) { try await coordinator.resume(featureId: f) }
        await launcher.releaseOpens()
        try await first.value
        #expect(try store.runs(featureId: f).count == 1)
        #expect(await launcher.openCalls.count == 1)

        // Live now.
        await #expect(throws: CoordinatorError.alreadyRunning(featureId: f)) { try await coordinator.execute(featureId: f) }
        await #expect(throws: CoordinatorError.alreadyRunning(featureId: f)) { try await coordinator.resume(featureId: f) }
        #expect(try store.runs(featureId: f).count == 1)

        #expect(CoordinatorError.alreadyRunning(featureId: 4).errorDescription?.contains("#4 is already running") == true)
        #expect(CoordinatorError.closed(featureId: 4, status: .done).errorDescription == "Feature #4 is done. Move it back to Ready before executing it.")
    }

    /// Finding 8: Execute on a queued feature takes it out of the queue and starts it.
    @Test func singleExecuteOfAQueuedFeatureLeavesTheQueue() async throws {
        let p = try project("Alpha", cap: 1)
        let ids = try (1...2).map { try store.createFeature(projectId: p.id!, title: "F\($0)", status: .ready).id! }
        try await coordinator.execute(try coordinator.plan(featureIds: ids))
        #expect(coordinator.queue == [ids[1]])
        try await coordinator.execute(featureId: ids[1])
        #expect(coordinator.queue.isEmpty)
        #expect(coordinator.isLive(featureId: ids[1]))
    }

    /// Finding 9: a PR refresh doesn't write over a feature that changed while `gh` was running.
    @Test func prRefreshSkipsFeaturesThatChangedMeanwhile() async throws {
        let p = try project("Alpha")
        let moved = try store.createFeature(projectId: p.id!, title: "Moved", status: .inProgress).id!
        let relinked = try store.createFeature(projectId: p.id!, title: "Relinked", status: .inProgress).id!
        try store.updateFeature(id: moved, FeatureChange(status: .review, prUrl: "https://x/pull/1"), author: "claude")
        try store.updateFeature(id: relinked, FeatureChange(status: .review, prUrl: "https://x/pull/2"), author: "claude")
        await prs.set("https://x/pull/1", .merged)
        await prs.set("https://x/pull/2", .closed)
        let store = store
        await prs.setWhileAsking { url in
            if url.hasSuffix("/1") {
                // The user sends it back for changes while gh is checking.
                try store.updateFeature(id: moved, FeatureChange(status: .inProgress), author: "user")
            } else {
                // Claude opens a new PR while gh is checking the old one.
                try store.updateFeature(id: relinked, FeatureChange(prUrl: "https://x/pull/3"), author: "claude")
            }
        }

        await coordinator.refreshPRStates()

        let m = try #require(try store.feature(id: moved))
        #expect(m.status == .inProgress)
        #expect(m.prState == nil)
        let r = try #require(try store.feature(id: relinked))
        #expect(r.status == .review)
        #expect(r.prUrl == "https://x/pull/3")
        #expect(r.prState == nil)
        #expect(try store.notes(featureId: relinked).allSatisfy { !$0.body.contains("closed without merging") })
        #expect(coordinator.lastError == nil)
    }

    /// Finding 10: re-executing a renamed feature reuses its first worktree.
    @Test func reExecuteKeepsTheFirstWorktreeAfterARename() async throws {
        let p = try project("Alpha", worktree: true)
        let f = try store.createFeature(projectId: p.id!, title: "Old name", status: .ready).id!
        try await coordinator.execute(featureId: f)
        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        try store.updateFeature(id: f, FeatureChange(title: "Brand new name"), author: "user")

        try await coordinator.execute(featureId: f)
        let runs = try store.runs(featureId: f)
        #expect(runs.map(\.worktreeName) == ["feat-\(f)-old-name", "feat-\(f)-old-name"])
        let spec = try #require(await launcher.openCalls.last?.specs.first)
        #expect(spec.commandLine.contains("--worktree feat-\(f)-old-name "))
        #expect(spec.commandLine.contains("-n 'foreman #\(f) Brand new name'"))
    }

    /// Finding 11: a hung `gh` doesn't hold up liveness or the queue.
    @Test func slowPRCheckDoesNotDelayLiveness() async throws {
        let p = try project("Alpha", cap: 1)
        let ids = try (1...2).map { try store.createFeature(projectId: p.id!, title: "F\($0)", status: .ready).id! }
        let reviewing = try store.createFeature(projectId: p.id!, title: "R", status: .inProgress).id!
        try store.updateFeature(id: reviewing, FeatureChange(status: .review, prUrl: "https://x/pull/1"), author: "claude")
        try await coordinator.execute(try coordinator.plan(featureIds: ids))
        await prs.setWhileAsking { _ in try await Task.sleep(for: .seconds(60)) }

        pollEvery(liveness: .milliseconds(10), prs: .milliseconds(10))
        let task = Task { await coordinator.runBackgroundRefresh() }
        try await waitUntil { await prs.asked.count == 1 }
        await launcher.close("term-1")
        // The queue empties as the launch begins; the feature is live once it returns.
        try await waitUntil { coordinator.isLive(featureId: ids[1]) }
        #expect(coordinator.queue.isEmpty)
        #expect(await prs.asked.count == 1)
        task.cancel()
        await task.value
    }

    // MARK: - Stalled sessions

    func sessionEndedNotes(_ featureId: Int64) throws -> [Note] {
        try store.notes(featureId: featureId).filter { $0.body == ExecutionCoordinator.sessionEndedNote }
    }

    @Test func closingAnInProgressTerminalStallsAndNotesOnce() async throws {
        let p = try project("Alpha")
        let f = try store.createFeature(projectId: p.id!, title: "Thing", status: .ready).id!
        try await coordinator.execute(featureId: f)
        await coordinator.refreshLiveness()
        let feature = try #require(try store.feature(id: f))
        #expect(!coordinator.isStalled(feature))
        #expect(try sessionEndedNotes(f).isEmpty)

        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        #expect(coordinator.isStalled(feature))
        let notes = try sessionEndedNotes(f)
        #expect(notes.count == 1)
        #expect(notes.first?.author == "foreman")
        #expect(notes.first?.kind == .note)
        #expect(try store.runs(featureId: f).first?.endedAt != nil)

        // Later polls, and a restarted app on the same database, don't write it again.
        await coordinator.refreshLiveness()
        await coordinator.refreshLiveness()
        let restarted = ExecutionCoordinator(store: store, launcher: launcher, prChecker: prs)
        #expect(!restarted.isStalled(feature), "unknown until the first poll")
        await restarted.refreshLiveness()
        #expect(restarted.isStalled(feature))
        #expect(try sessionEndedNotes(f).count == 1)
    }

    @Test func resumeClearsStalledAndANewRunCanStallAgain() async throws {
        let p = try project("Alpha")
        let f = try store.createFeature(projectId: p.id!, title: "Thing", status: .ready).id!
        try await coordinator.execute(featureId: f)
        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        let feature = try #require(try store.feature(id: f))
        #expect(coordinator.isStalled(feature))

        // While the resumed tab opens the feature is starting, not stalled, and a poll doesn't end the new run.
        await launcher.holdOpens()
        let resume = Task { try await coordinator.resume(featureId: f) }
        try await waitUntil { await launcher.openCalls.count == 2 }
        #expect(coordinator.isStarting(featureId: f))
        #expect(!coordinator.isStalled(feature))
        await coordinator.refreshLiveness()
        #expect(!coordinator.isStalled(feature))
        await launcher.releaseOpens()
        try await resume.value
        await coordinator.refreshLiveness()
        #expect(coordinator.isLive(featureId: f))
        #expect(!coordinator.isStalled(feature))
        #expect(try sessionEndedNotes(f).count == 1)
        #expect(try store.runs(featureId: f).last?.endedAt == nil)

        // The resumed session's terminal closes too: one more note, for the new run.
        await launcher.close("term-2")
        await coordinator.refreshLiveness()
        await coordinator.refreshLiveness()
        #expect(coordinator.isStalled(feature))
        #expect(try sessionEndedNotes(f).count == 2)
    }

    @Test func featuresThatReachedReviewOrDoneAreNotFlagged() async throws {
        let p = try project("Alpha")
        let reviewed = try store.createFeature(projectId: p.id!, title: "Reviewed", status: .ready).id!
        let finished = try store.createFeature(projectId: p.id!, title: "Finished", status: .ready).id!
        try await coordinator.execute(try coordinator.plan(featureIds: [reviewed, finished]))
        try store.updateFeature(
            id: reviewed, FeatureChange(status: .review, prUrl: "https://x/pull/1"), author: "claude")
        try store.updateFeature(id: finished, FeatureChange(status: .done), author: "user", enforceContract: false)

        await launcher.close("term-1")
        await launcher.close("term-2")
        await coordinator.refreshLiveness()
        for id in [reviewed, finished] {
            #expect(!coordinator.isStalled(try #require(try store.feature(id: id))))
            #expect(try sessionEndedNotes(id).isEmpty)
            #expect(try store.runs(featureId: id).first?.endedAt != nil, "the run still ends, silently")
        }

        // Sent back after its session ended: stalled (it needs a Resume), but the ended run isn't noted late.
        try store.updateFeature(id: reviewed, FeatureChange(status: .inProgress), author: "user")
        await coordinator.refreshLiveness()
        #expect(coordinator.isStalled(try #require(try store.feature(id: reviewed))))
        #expect(try sessionEndedNotes(reviewed).isEmpty)
    }

    @Test func aKnownExitStatusIsNotedOnceWhateverTheStatus() async throws {
        let p = try project("Alpha")
        let working = try store.createFeature(projectId: p.id!, title: "Working", status: .ready).id!
        let reviewed = try store.createFeature(projectId: p.id!, title: "Reviewed", status: .ready).id!
        try await coordinator.execute(try coordinator.plan(featureIds: [working, reviewed]))
        try store.updateFeature(id: reviewed, FeatureChange(status: .review, prUrl: "https://x/pull/1"), author: "claude")
        await coordinator.refreshLiveness()
        #expect(await launcher.pollCandidates.last == ["term-1", "term-2"], "it asks about the latest runs' terminals")

        await launcher.close("term-1", exit: TerminalExit(status: 1))
        await launcher.close("term-2", exit: TerminalExit(status: 0))
        await coordinator.refreshLiveness()
        await coordinator.refreshLiveness()

        #expect(coordinator.isStalled(try #require(try store.feature(id: working))))
        #expect(coordinator.terminalExits["term-1"] == TerminalExit(status: 1))
        let workingNotes = try store.notes(featureId: working).filter { $0.kind == .note }.map(\.body)
        #expect(workingNotes == ["Session ended while in progress (claude exited with status 1)."])
        let reviewedNotes = try store.notes(featureId: reviewed).filter { $0.kind == .note }.map(\.body)
        #expect(reviewedNotes == ["Session ended: claude exited with status 0."])
    }

    @Test func sendAndRecentOutputUseTheLatestRunsTerminal() async throws {
        let p = try project("Alpha")
        let f = try store.createFeature(projectId: p.id!, title: "Thing", status: .ready).id!
        await #expect(throws: CoordinatorError.notLive(featureId: f)) { try await coordinator.send(text: "hi", featureId: f) }
        try await coordinator.execute(featureId: f)
        #expect(!coordinator.supportsSessionIO(featureId: f), "term-1 isn't a tmux session")
        await #expect(throws: LaunchError.unsupported("Reading a session's output")) {
            try await coordinator.recentOutput(featureId: f, lines: 10)
        }
    }

    @Test func failedLaunchIsNotNotedAndQueuedIsNotStalled() async throws {
        let p = try project("Alpha", cap: 1)
        let failed = try store.createFeature(projectId: p.id!, title: "Failed", status: .ready).id!
        await launcher.setFailure(.notAuthorized)
        await #expect(throws: LaunchError.notAuthorized) { try await coordinator.execute(featureId: failed) }
        await launcher.setFailure(nil)
        await coordinator.refreshLiveness()
        // No terminal ever opened: the launch-failure note covers it, and no session ended.
        #expect(try sessionEndedNotes(failed).isEmpty)
        #expect(coordinator.isStalled(try #require(try store.feature(id: failed))))

        // Queued behind another session: waiting for a slot, not stalled.
        let busy = try store.createFeature(projectId: p.id!, title: "Busy", status: .ready).id!
        try await coordinator.execute(featureId: busy)
        try await coordinator.execute(try coordinator.plan(featureIds: [failed]))
        #expect(coordinator.queue == [failed])
        #expect(!coordinator.isStalled(try #require(try store.feature(id: failed))))
    }

    // MARK: - Events

    /// Collects `onEvent` calls.
    func recordEvents() -> EventLog {
        let log = EventLog()
        coordinator.onEvent = { log.events.append($0) }
        return log
    }

    @Test func queuedStartAndSessionEndEmitEventsOnce() async throws {
        let p = try project("Alpha", cap: 1)
        let ids = try (1...2).map { try store.createFeature(projectId: p.id!, title: "F\($0)", status: .ready).id! }
        let log = recordEvents()
        try await coordinator.execute(try coordinator.plan(featureIds: ids))
        #expect(log.events.isEmpty, "a start the user asked for isn't an event")

        await coordinator.refreshLiveness()
        #expect(log.events.isEmpty, "the first poll only learns what is live")

        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        #expect(log.events == [.sessionEnded(featureId: ids[0]), .queuedFeatureStarted(featureId: ids[1])])

        await coordinator.refreshLiveness()
        await coordinator.refreshLiveness()
        #expect(log.events.count == 2, "nothing changed, nothing more is emitted")
    }

    @Test func aSessionEndIsReportedOnceAcrossRelaunches() async throws {
        let p = try project("Alpha")
        let f = try store.createFeature(projectId: p.id!, title: "F", status: .ready).id!
        try await coordinator.execute(featureId: f)
        await launcher.close("term-1")

        // The app quit before it saw the terminal close: the next launch reports it, once.
        let relaunched = ExecutionCoordinator(store: store, launcher: launcher, prChecker: prs)
        let log = EventLog()
        relaunched.onEvent = { log.events.append($0) }
        await relaunched.refreshLiveness()
        await relaunched.refreshLiveness()
        #expect(log.events == [.sessionEnded(featureId: f)])

        // A later launch doesn't report it again.
        let again = ExecutionCoordinator(store: store, launcher: launcher, prChecker: prs)
        let later = EventLog()
        again.onEvent = { later.events.append($0) }
        await again.refreshLiveness()
        #expect(later.events.isEmpty)
    }

    @Test func aSessionEndingAfterReviewIsNotReported() async throws {
        let p = try project("Alpha")
        let f = try store.createFeature(projectId: p.id!, title: "F", status: .ready).id!
        try await coordinator.execute(featureId: f)
        await coordinator.refreshLiveness()
        try store.updateFeature(id: f, FeatureChange(status: .review, prUrl: "https://x/pull/1"), author: "claude")
        let log = recordEvents()
        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        #expect(log.events.isEmpty)
    }

    @Test func resumeIsNotASessionEnd() async throws {
        let p = try project("Alpha")
        let f = try store.createFeature(projectId: p.id!, title: "F", status: .ready).id!
        try await coordinator.execute(featureId: f)
        await coordinator.refreshLiveness()
        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        let log = recordEvents()
        try await coordinator.resume(featureId: f)
        await coordinator.refreshLiveness()
        #expect(log.events.isEmpty)
    }

    @Test func queuedLaunchFailureEmitsAnEvent() async throws {
        let p = try project("Alpha", cap: 1)
        let ids = try (1...2).map { try store.createFeature(projectId: p.id!, title: "F\($0)", status: .ready).id! }
        try await coordinator.execute(try coordinator.plan(featureIds: ids))
        let log = recordEvents()
        await launcher.setFailure(.script(message: "boom", code: -1))
        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        let reason = LaunchError.script(message: "boom", code: -1).localizedDescription
        #expect(log.events == [.sessionEnded(featureId: ids[0]), .launchFailed(featureId: ids[1], reason: reason)])
        #expect(coordinator.queue.isEmpty)
    }

    @Test func untrustedQueuedFeatureEmitsLaunchFailed() async throws {
        let p = try project("Alpha", cap: 1)
        let ids = try (1...2).map { try store.createFeature(projectId: p.id!, title: "F\($0)", status: .ready).id! }
        try await coordinator.execute(try coordinator.plan(featureIds: ids))
        let log = recordEvents()
        coordinator.trustCheck = { _ in false }
        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        let reason = CoordinatorError.untrustedWorkspace(path: p.repoPath).errorDescription!
        #expect(log.events == [.sessionEnded(featureId: ids[0]), .launchFailed(featureId: ids[1], reason: reason)])
    }
}

@MainActor
final class EventLog {
    var events: [CoordinatorEvent] = []
}
