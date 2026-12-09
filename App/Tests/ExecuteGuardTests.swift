import ForemanLaunch
import ForemanStore
import Foundation
import Testing
@testable import Foreman

/// `canExecute` / `canResume`, the banner, and adding a project through git.
@MainActor
@Suite struct ExecuteGuardTests {
    @Test func canExecuteRefusesClosedLiveAndMissingFeatures() throws {
        let temp = try TempModel()
        let model = temp.model
        let p = try temp.addProject("p")
        let ready = try temp.store.createFeature(projectId: p, title: "ready", status: .ready).key
        let review = try temp.store.createFeature(projectId: p, title: "review", status: .review).key
        let done = try temp.store.createFeature(projectId: p, title: "done", status: .done).key
        let dropped = try temp.store.createFeature(projectId: p, title: "dropped", status: .dropped).key
        let live = try temp.store.createFeature(projectId: p, title: "live", status: .inProgress).key
        model.reload()
        model.simulatedLiveIds = [live]

        #expect(model.canExecute(ready))
        #expect(model.canExecute(review))
        #expect(!model.canExecute(done))
        #expect(model.executeRefusal(done) == "#\(done) is done.")
        #expect(!model.canExecute(dropped))
        #expect(!model.canExecute(live))
        #expect(model.executeRefusal(live) == "#\(live) is already running.")
        #expect(!model.canExecute(9999))

        #expect(!model.canExecute(selection: []))
        #expect(model.canExecute(selection: [ready]))
        #expect(!model.canExecute(selection: [done]))
        #expect(model.canExecute(selection: [done, live]), "several go to the bulk sheet, which reports skips")
    }

    @Test func canResumeNeedsARunAndNoLiveSession() throws {
        let temp = try TempModel()
        let model = temp.model
        let p = try temp.addProject("p")
        let f = try temp.store.createFeature(projectId: p, title: "f", status: .inProgress).key
        model.reload()
        #expect(!model.canResume(f), "never executed")

        try temp.store.addRun(Run(featureId: f, sessionId: "s-1", workingDirectory: temp.dir.path))
        model.reload()
        #expect(model.canResume(f))
        model.simulatedLiveIds = [f]
        #expect(!model.canResume(f), "the session is still open")
    }

    @Test func stalledNeedsInProgressARunAndNoSession() throws {
        let temp = try TempModel()
        let model = temp.model
        let p = try temp.addProject("p")
        let working = try temp.store.createFeature(projectId: p, title: "working", status: .inProgress).key
        let fresh = try temp.store.createFeature(projectId: p, title: "fresh", status: .inProgress).key
        let reviewing = try temp.store.createFeature(projectId: p, title: "review", status: .review).key
        for id in [working, reviewing] {
            try temp.store.addRun(Run(featureId: id, sessionId: "s-\(id)", workingDirectory: temp.dir.path))
        }
        model.reload()
        func stalled(_ id: Int64) throws -> Bool { model.isStalled(try #require(model.feature(id: id))) }

        #expect(try stalled(working))
        #expect(try !stalled(fresh), "never executed")
        #expect(try !stalled(reviewing), "in review, not in progress")
        model.simulatedLiveIds = [working]
        #expect(try !stalled(working), "its session is open")
    }

    @Test func refusedSingleExecuteOpensNothingAndSaysWhy() async throws {
        let launcher = FakeLauncher()
        let temp = try TempModel(launcher: launcher)
        let model = temp.model
        let p = try temp.addProject("p")
        let done = try temp.store.createFeature(projectId: p, title: "done", status: .done).key
        let live = try temp.store.createFeature(projectId: p, title: "live", status: .inProgress).key
        try temp.store.addRun(Run(featureId: live, sessionId: "s-1", workingDirectory: temp.dir.path))
        model.reload()
        model.simulatedLiveIds = [live]

        model.requestExecute(featureIds: [done])
        #expect(model.errorMessage == "#\(done) is done.")
        model.errorMessage = nil
        model.requestExecute(featureIds: [live])
        #expect(model.errorMessage == "#\(live) is already running.")
        model.resume(featureId: live)

        try await Task.sleep(for: .milliseconds(200))
        #expect(launcher.openedSpecs.isEmpty)
        #expect(try temp.store.runs(featureId: live).count == 1, "Resume of a live session added no run")
        #expect(model.activeSheet == nil)
    }

    @Test func queuedFeatureCantBeExecutedOrResumedAgain() async throws {
        let launcher = FakeLauncher()
        let temp = try TempModel(launcher: launcher)
        let model = temp.model
        model.simulatedLiveIds = nil  // ask the real coordinator
        let p = try temp.addProject("p")
        var project = try #require(model.project(id: p))
        project.maxParallel = 1
        model.updateProject(project)
        let a = try temp.store.createFeature(projectId: p, title: "a", status: .ready).key
        let b = try temp.store.createFeature(projectId: p, title: "b", status: .ready).key
        model.reload()

        model.requestExecute(featureIds: [a, b])
        guard case .bulkExecute(let plan) = model.activeSheet else {
            Issue.record("expected the bulk sheet")
            return
        }
        model.activeSheet = nil
        model.start(plan)
        for _ in 0..<200 where !model.isQueued(b) || launcher.openedSpecs.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.isQueued(b))
        #expect(!model.canExecute(b))
        #expect(model.executeRefusal(b) == "#\(b) is already queued.")
        #expect(!model.canResume(b))

        await model.coordinator.refreshLiveness()
        #expect(model.isLive(a))
        #expect(!model.canExecute(a))
        #expect(!model.canResume(a))

        let opened = launcher.openedSpecs.count
        model.requestExecute(featureIds: [b])
        try await Task.sleep(for: .milliseconds(100))
        #expect(launcher.openedSpecs.count == opened)
    }

    @Test func dismissedBannerErrorStaysAwayUntilADifferentOne() throws {
        let temp = try TempModel()
        let model = temp.model
        #expect(model.bannerError == nil)

        model.coordinator.lastError = "Ghostty isn't running"
        #expect(model.bannerError == "Ghostty isn't running")
        model.dismissBannerError()
        #expect(model.coordinator.lastError == nil)
        #expect(model.bannerError == nil)

        // The next background refresh fails the same way: the banner doesn't come back.
        model.coordinator.lastError = "Ghostty isn't running"
        #expect(model.bannerError == nil)

        model.coordinator.lastError = "#3: gh failed"
        #expect(model.bannerError == "#3: gh failed", "a new problem shows")
        model.dismissBannerError()
        model.coordinator.lastError = "Ghostty isn't running"
        #expect(model.bannerError == "Ghostty isn't running", "only the last dismissed message is held back")
    }

    @Test func addingAProjectStoresTheMainCheckout() throws {
        let temp = try TempModel()
        let model = temp.model
        let main = temp.dir.appendingPathComponent("Foreman", isDirectory: true)
        let worktree = main.appendingPathComponent(".claude/worktrees/feature-x", isDirectory: true)
        // A linked worktree: --git-common-dir names the main repo's .git.
        let git: GitRunner = { arguments, directory in
            guard directory.hasPrefix(main.path) else { return nil }
            if arguments.contains("--git-common-dir") { return main.appendingPathComponent(".git").path }
            return directory
        }

        let project = try model.addProject(at: worktree, git: git)
        #expect(project.name == "Foreman")
        #expect(project.repoPath == FeatureStore.normalise(main.path))
        #expect(model.sidebarSelection == .project(try #require(project.id)))

        #expect(throws: StoreError.self, "the main checkout is already tracked") {
            try model.addProject(at: main.appendingPathComponent("Sources", isDirectory: true), git: git)
        }
    }

    @Test func addingAFolderOutsideGitFails() throws {
        let temp = try TempModel()
        let model = temp.model
        let folder = URL(fileURLWithPath: "/tmp/not-a-repo", isDirectory: true)
        let noGit: GitRunner = { _, _ in nil }

        #expect(throws: AppModel.AddProjectError.notARepository(folder: "/tmp/not-a-repo")) {
            try model.addProject(at: folder, git: noGit)
        }
        #expect(AppModel.AddProjectError.notARepository(folder: "~/Code/x").localizedDescription
            == "~/Code/x isn't a git repository.")
        #expect(model.projects.isEmpty)
    }
}
