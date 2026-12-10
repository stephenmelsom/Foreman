import ForemanLaunch
import ForemanStore
import Foundation
import Testing
@testable import Foreman

/// An `AppModel` on a fresh temp database with fake launcher and checker, removed when it goes away.
/// Liveness is simulated (`simulatedLiveIds`) so no test calls into `ExecutionCoordinator`.
@MainActor
final class TempModel {
    let dir: URL
    let path: String
    let model: AppModel

    init(
        watchChanges: Bool = false, launcher: FakeLauncher = FakeLauncher(), notifier: (any FeatureNotifier)? = nil,
        defaults: UserDefaults = .standard, github: FakePRMerger? = nil
    ) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-app-tests-\(UUID().uuidString)")
        path = dir.appendingPathComponent("foreman.db").path
        var configuration = AppConfiguration.testing
        configuration.watchChanges = watchChanges
        // With a fake GitHub, it answers PR state checks too, so merges reach done.
        model = try AppModel(
            storePath: path, launcher: launcher, prChecker: github ?? FakePRStatusChecker(),
            merger: github ?? FakePRMerger(),
            configuration: configuration, notifier: notifier, notificationDefaults: defaults)
        model.simulatedLiveIds = []
    }

    var store: FeatureStore { model.store }

    /// A git that treats every folder as the top of its own repository (and no folder as a linked worktree).
    static let everyFolderIsARepo: GitRunner = { arguments, directory in
        arguments.last == "--show-toplevel" ? directory : nil
    }

    func addProject(_ name: String, doneKind: DoneKind = .pr) throws -> Int64 {
        let project = try model.addProject(
            at: dir.appendingPathComponent(name, isDirectory: true), git: Self.everyFolderIsARepo)
        if doneKind != project.doneKind {
            var edited = project
            edited.doneKind = doneKind
            model.updateProject(edited)
        }
        return try #require(project.id)
    }

    deinit { try? FileManager.default.removeItem(at: dir) }
}

@MainActor
@Suite struct AppModelTests {
    @Test func projectTotalsSumTheRunsOfEachProjectsFeatures() throws {
        let temp = try TempModel()
        let a = try temp.addProject("a")
        let b = try temp.addProject("b")
        for tokens in [100, 20] {
            let feature = try temp.store.createFeature(projectId: a, title: "f\(tokens)")
            let run = try temp.store.addRun(
                Run(featureId: feature.id!, sessionId: UUID().uuidString, workingDirectory: "/"))
            try temp.store.setUsage(
                runId: run.id!, RunUsage(outputTokens: tokens, responses: 1, duration: 60))
        }
        temp.model.reload()

        #expect(temp.model.projectTotals[a]?.tokensOut == 120)
        #expect(temp.model.projectTotals[a]?.duration == 120)
        #expect(temp.model.projectTotals[b] == nil)
    }

    @Test func sidebarCountsCoverReviewRunningAndOpenFeatures() throws {
        let temp = try TempModel()
        let model = temp.model
        let a = try temp.addProject("a")
        let b = try temp.addProject("b")
        let store = temp.store
        let r1 = try store.createFeature(projectId: a, title: "r1", status: .review)
        try store.createFeature(projectId: b, title: "r2", status: .review)
        let running = try store.createFeature(projectId: b, title: "running", status: .inProgress)
        try store.createFeature(projectId: a, title: "done", status: .done)
        try store.createFeature(projectId: a, title: "dropped", status: .dropped)
        try store.createFeature(projectId: a, title: "idea")
        model.reload()

        #expect(model.reviewCount == 2)
        #expect(model.runningCount == 0)
        model.simulatedLiveIds = [running.key, r1.key]
        #expect(model.runningCount == 2)
        #expect(model.openCount(projectId: a) == 2, "review + idea; done and dropped don't count")
        #expect(model.openCount(projectId: b) == 2)
        #expect(model.projects.map(\.name) == ["a", "b"])
    }

    @Test func visibleFeaturesFollowSidebarAndSearchAndPruneSelection() throws {
        let temp = try TempModel()
        let model = temp.model
        let a = try temp.addProject("alpha")
        let b = try temp.addProject("beta")
        let store = temp.store
        let review = try store.createFeature(projectId: a, title: "Review me", status: .review)
        let idea = try store.createFeature(projectId: a, title: "Idea one")
        let other = try store.createFeature(projectId: b, title: "Beta thing", status: .ready, priority: 2)
        model.reload()

        model.sidebarSelection = .allFeatures
        #expect(model.sections.map(\.status) == [.review, .ready, .idea])
        #expect(model.visibleFeatures.map(\.key) == [review.key, other.key, idea.key])

        model.searchText = "beta"
        #expect(model.visibleFeatures.map(\.key) == [other.key], "the project name matches too")
        model.searchText = ""

        model.featureSelection = [idea.key, other.key]
        model.sidebarSelection = .project(a)
        #expect(model.visibleFeatures.map(\.key) == [review.key, idea.key])
        #expect(model.featureSelection == [idea.key], "switching scope drops hidden selections")

        model.sidebarSelection = .reviewQueue
        #expect(model.visibleFeatures.map(\.key) == [review.key])
        #expect(model.featureSelection.isEmpty)
    }

    @Test func selectingOneFeatureLoadsItsDetail() throws {
        let temp = try TempModel()
        let model = temp.model
        let p = try temp.addProject("p")
        let f = try temp.store.createFeature(projectId: p, title: "Thing")
        let g = try temp.store.createFeature(projectId: p, title: "Other")
        model.reload()

        model.featureSelection = [f.key]
        #expect(model.selectedDetail?.feature.id == f.id)
        model.addNote(featureId: f.key, body: "  hello  ")
        #expect(model.selectedDetail?.notes.map(\.body) == ["hello"])
        #expect(model.selectedDetail?.notes.first?.author == Author.user)
        model.addNote(featureId: f.key, body: "   ")
        #expect(model.selectedDetail?.notes.count == 1, "blank notes are ignored")

        model.featureSelection = [f.key, g.key]
        #expect(model.selectedDetail == nil, "a multi-selection has no single detail")
        #expect(model.selectedFeatures.map(\.key) == [f.key, g.key])
    }

    @Test func contractViolationAsksBeforeOverriding() throws {
        let temp = try TempModel()
        let model = temp.model
        let p = try temp.addProject("p", doneKind: .pr)
        let f = try temp.store.createFeature(projectId: p, title: "Thing", status: .inProgress)
        model.reload()

        model.setStatus(featureId: f.key, to: .review)
        let pending = try #require(model.pendingOverride)
        #expect(pending.featureId == f.key)
        #expect(pending.violation == .missingPullRequest(status: .review))
        #expect(pending.message == "This project's definition of done is an open PR, and none is recorded. Mark it anyway?")
        #expect(model.feature(id: f.key)?.status == .inProgress, "nothing changes until the user confirms")
        #expect(model.errorMessage == nil)

        model.confirmOverride(pending)
        #expect(model.pendingOverride == nil)
        #expect(model.feature(id: f.key)?.status == .review)
        let note = try #require(try temp.store.notes(featureId: f.key).last)
        #expect(note.kind == .status)
        #expect(note.author == Author.user)
        #expect(note.body == "In Progress → Review")
    }

    @Test func contractMessagesPerKindAndManualPassesStraightThrough() throws {
        let temp = try TempModel()
        let model = temp.model
        let commit = try temp.addProject("commit", doneKind: .commit)
        let manual = try temp.addProject("manual", doneKind: .manual)
        let c = try temp.store.createFeature(projectId: commit, title: "c", status: .inProgress)
        let m = try temp.store.createFeature(projectId: manual, title: "m", status: .inProgress)
        model.reload()

        model.setStatus(featureId: c.key, to: .done)
        #expect(model.pendingOverride?.violation == .missingBranch(status: .done))
        #expect(model.pendingOverride?.message.contains("commit on a branch") == true)
        model.pendingOverride = nil
        #expect(model.feature(id: c.key)?.status == .inProgress, "cancelling leaves the status alone")

        model.setStatus(featureId: m.key, to: .done)
        #expect(model.pendingOverride == nil)
        #expect(model.feature(id: m.key)?.status == .done)

        model.setStatus(featureId: c.key, to: .ready)
        #expect(model.pendingOverride == nil, "statuses outside review/done aren't gated")
        #expect(model.feature(id: c.key)?.status == .ready)
    }

    @Test func sendBackAndDropWriteStatusNotes() throws {
        let temp = try TempModel()
        let model = temp.model
        let p = try temp.addProject("p", doneKind: .manual)
        let f = try temp.store.createFeature(projectId: p, title: "f", status: .review)
        model.reload()

        model.sendBack(featureId: f.key, note: "  tests are flaky ")
        #expect(model.feature(id: f.key)?.status == .inProgress)
        #expect(try temp.store.notes(featureId: f.key).last?.body == "Review → In Progress: changes requested: tests are flaky")

        model.drop(featureId: f.key)
        #expect(model.feature(id: f.key)?.status == .dropped)
        #expect(try temp.store.notes(featureId: f.key).last?.author == Author.user)
    }

    @Test func createFeatureSelectsItAndRevealsItsProject() throws {
        let temp = try TempModel()
        let model = temp.model
        let p = try temp.addProject("p")
        model.sidebarSelection = .reviewQueue
        model.searchText = "zzz"

        let created = try #require(model.createFeature(
            projectId: p, title: "New", body: "spec", acceptance: "acc", priority: 3, status: .ready))
        #expect(created.createdBy == Author.user)
        #expect(created.priority == 3)
        #expect(model.sidebarSelection == .project(p), "the review queue wouldn't show a Ready feature")
        #expect(model.searchText.isEmpty)
        #expect(model.featureSelection == [created.key])
        #expect(model.visibleFeatures.map(\.key) == [created.key])
        #expect(model.defaultProjectIdForNewFeature == p)
    }

    @Test func duplicateProjectsAreRejectedAndRemovalCascades() throws {
        let temp = try TempModel()
        let model = temp.model
        let p = try temp.addProject("repo")
        #expect(model.sidebarSelection == .project(p), "adding a project selects it")
        #expect(throws: StoreError.self) {
            try model.addProject(
                at: temp.dir.appendingPathComponent("repo/", isDirectory: true), git: TempModel.everyFolderIsARepo)
        }
        let f = try temp.store.createFeature(projectId: p, title: "f")
        model.reload()
        model.featureSelection = [f.key]

        model.removeProject(id: p)
        #expect(model.projects.isEmpty)
        #expect(model.features.isEmpty)
        #expect(model.featureSelection.isEmpty)
        #expect(model.sidebarSelection == .allFeatures, "a removed project's row can't stay selected")
    }

    @Test func reloadPicksUpAnotherConnectionsWrites() throws {
        let temp = try TempModel()
        let model = temp.model
        let p = try temp.addProject("p")
        let f = try temp.store.createFeature(projectId: p, title: "f", status: .ready)
        model.reload()
        model.featureSelection = [f.key]

        // A second store on the same file stands in for a foreman-mcp process.
        let other = try FeatureStore(path: temp.path)
        try other.updateFeature(id: f.key, FeatureChange(status: .inProgress, branch: "feat-1-f"), author: "claude:abc")
        try other.addNote(featureId: f.key, author: "claude:abc", kind: .question, body: "Which API?")
        let added = try other.createFeature(projectId: p, title: "from claude", createdBy: "claude:abc")
        try other.addRun(Run(featureId: f.key, sessionId: "s-1", workingDirectory: temp.dir.path))

        #expect(model.features.count == 1, "nothing changes before a reload")
        model.reload()
        #expect(model.features.map(\.key).sorted() == [f.key, added.key])
        #expect(model.feature(id: f.key)?.branch == "feat-1-f")
        #expect(model.latestRuns[f.key]?.sessionId == "s-1")
        #expect(model.lastNoteDates[f.key] != nil)
        #expect(model.hasRecentActivity(f.key))
        #expect(!model.hasRecentActivity(added.key))
        #expect(model.selectedDetail?.notes.last?.kind == .question)
        #expect(model.selectedDetail?.runs.count == 1)
    }

    @Test func changeWatcherReloadsWithinAboutASecond() async throws {
        let temp = try TempModel(watchChanges: true)
        let model = temp.model
        let p = try temp.addProject("p")
        model.start()
        defer { model.stop() }

        let other = try FeatureStore(path: temp.path)
        let added = try other.createFeature(projectId: p, title: "external")
        let deadline = ContinuousClock.now + .seconds(5)
        while model.feature(id: added.key) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(model.feature(id: added.key)?.title == "external")
    }
}
