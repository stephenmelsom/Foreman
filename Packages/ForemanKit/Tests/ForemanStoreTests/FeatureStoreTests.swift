import Foundation
import Testing
@testable import ForemanStore

/// A store on a fresh temp file, removed when the test's value goes away.
final class TempStore {
    let dir: URL
    let store: FeatureStore

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-tests-\(UUID().uuidString)")
        store = try FeatureStore(path: dir.appendingPathComponent("foreman.db").path)
    }

    deinit { try? FileManager.default.removeItem(at: dir) }
}

@Suite struct FeatureStoreTests {
    @Test func openQuestionsAreThoseNoUserNoteFollowed() throws {
        let temp = try TempStore()
        let store = temp.store
        let project = try store.addProject(Project(name: "p", repoPath: temp.dir.path + "/repo"))
        let asking = try store.createFeature(projectId: project.id!, title: "asking", status: .inProgress).id!
        let answered = try store.createFeature(projectId: project.id!, title: "answered", status: .inProgress).id!
        let closed = try store.createFeature(projectId: project.id!, title: "closed", status: .done).id!
        try store.addNote(featureId: asking, author: "claude", kind: .question, body: "first")
        try store.addNote(featureId: asking, author: "claude", kind: .question, body: "second")
        try store.addNote(featureId: asking, author: "claude", kind: .progress, body: "carrying on")
        try store.addNote(featureId: answered, author: "claude", kind: .question, body: "which?")
        try store.addNote(featureId: answered, author: "user", body: "this")
        try store.addNote(featureId: closed, author: "claude", kind: .question, body: "too late")

        #expect(try store.openQuestions().mapValues(\.body) == [asking: "second"])

        try store.addNote(featureId: answered, author: "claude", kind: .question, body: "and now?")
        #expect(try store.openQuestions()[answered]?.body == "and now?")
    }

    @Test func projectCRUDAndNormalisedPaths() throws {
        let temp = try TempStore()
        let store = temp.store
        let project = try store.addProject(Project(name: "Whittle", repoPath: temp.dir.path + "/repo/"))
        #expect(project.id != nil)
        #expect(!project.repoPath.hasSuffix("/"))
        #expect(try store.project(repoPath: temp.dir.path + "/repo")?.id == project.id)
        #expect(throws: StoreError.duplicateProject(project.repoPath)) {
            try store.addProject(Project(name: "Again", repoPath: temp.dir.path + "/repo"))
        }

        #expect(!project.cleanUpOnMerge)
        #expect(!project.deleteMergedBranch)
        #expect(project.mergeMethod == nil)
        #expect(!project.mergeDeletesBranch)

        var edited = project
        edited.maxParallel = 2
        edited.doneKind = .commit
        edited.cleanUpOnMerge = true
        edited.deleteMergedBranch = true
        edited.mergeMethod = .rebase
        edited.mergeDeletesBranch = true
        try store.updateProject(edited)
        let fetched = try #require(try store.project(id: project.id!))
        #expect(fetched.maxParallel == 2)
        #expect(fetched.doneKind == .commit)
        #expect(fetched.doneChecklist == Project.defaultDoneChecklist)
        #expect(fetched.cleanUpOnMerge)
        #expect(fetched.deleteMergedBranch)
        #expect(fetched.mergeMethod == .rebase)
        #expect(fetched.mergeDeletesBranch)

        edited.mergeMethod = nil
        try store.updateProject(edited)
        #expect(try store.project(id: project.id!)?.mergeMethod == nil)
    }

    @Test func featuresSortByStatusThenPriority() throws {
        let temp = try TempStore()
        let store = temp.store
        let p = try store.addProject(Project(name: "P", repoPath: temp.dir.path)).id!
        let idea = try store.createFeature(projectId: p, title: "idea")
        let ready = try store.createFeature(projectId: p, title: "ready low", status: .ready)
        let readyHigh = try store.createFeature(projectId: p, title: "ready high", status: .ready, priority: 5)
        let running = try store.createFeature(projectId: p, title: "running", status: .inProgress)
        let ids = try store.features(projectId: p).map(\.id)
        #expect(ids == [running.id, readyHigh.id, ready.id, idea.id])
        #expect(try store.features(statuses: [.ready]).map(\.id) == [readyHigh.id, ready.id])
        #expect(throws: StoreError.noSuchProject(999)) { try store.createFeature(projectId: 999, title: "x") }
    }

    @Test func statusChangeWritesNoteAndContractIsEnforced() throws {
        let temp = try TempStore()
        let store = temp.store
        let p = try store.addProject(Project(name: "P", repoPath: temp.dir.path)).id!
        let f = try store.createFeature(projectId: p, title: "Thing", status: .ready).id!

        try store.updateFeature(id: f, FeatureChange(status: .inProgress), author: "foreman")
        #expect(throws: DoneContractViolation.missingPullRequest(status: .review)) {
            try store.updateFeature(id: f, FeatureChange(status: .review), author: "claude:abc")
        }
        // Rejected change left the feature alone.
        #expect(try store.feature(id: f)?.status == .inProgress)

        // PR URL and status in one call satisfy the contract.
        let updated = try store.updateFeature(
            id: f, FeatureChange(status: .review, branch: "feat-1-thing", prUrl: "https://github.com/o/r/pull/1"),
            author: "claude:abc")
        #expect(updated.status == .review)
        #expect(updated.prUrl == "https://github.com/o/r/pull/1")

        // The app may override the contract.
        let g = try store.createFeature(projectId: p, title: "Other").id!
        try store.updateFeature(id: g, FeatureChange(status: .done), author: "user", enforceContract: false)
        #expect(try store.feature(id: g)?.status == .done)

        let notes = try store.notes(featureId: f)
        #expect(notes.map(\.kind) == [.status, .status])
        #expect(notes.map(\.body) == ["Ready → In Progress", "In Progress → Review"])
        #expect(notes.last?.author == "claude:abc")
    }

    @Test func statusNoteSuffixAndNonStatusChangesWriteNoNote() throws {
        let temp = try TempStore()
        let store = temp.store
        let p = try store.addProject(Project(name: "P", repoPath: temp.dir.path, doneKind: .manual)).id!
        let f = try store.createFeature(projectId: p, title: "T", status: .review).id!
        try store.updateFeature(id: f, FeatureChange(title: "T2", priority: 3), author: "user")
        #expect(try store.notes(featureId: f).isEmpty)
        try store.updateFeature(
            id: f, FeatureChange(status: .inProgress, statusNote: "changes requested: rename it"), author: "user")
        #expect(try store.notes(featureId: f).map(\.body) == ["Review → In Progress: changes requested: rename it"])
    }

    @Test func commitContractNeedsBranch() throws {
        let contract = DoneContract(kind: .commit, checklist: "- commit")
        var feature = Feature(projectId: 1, title: "x")
        #expect(throws: DoneContractViolation.missingBranch(status: .review)) {
            try contract.validate(moving: feature, to: .review)
        }
        try contract.validate(moving: feature, to: .inProgress)
        feature.branch = "b"
        try contract.validate(moving: feature, to: .review)
        try DoneContract(kind: .manual, checklist: "").validate(moving: Feature(projectId: 1, title: "y"), to: .done)
    }

    @Test func contractMarkdownIncludesAcceptance() {
        let contract = DoneContract(kind: .pr, checklist: "- open a PR", acceptance: "- dark mode toggles")
        #expect(contract.markdown.contains("Pull request opened"))
        #expect(contract.markdown.contains("- open a PR"))
        #expect(contract.markdown.contains("- dark mode toggles"))
        #expect(!DoneContract(kind: .pr, checklist: "- x").markdown.contains("Acceptance"))
    }

    @Test func detailNotesRunsAndCascade() throws {
        let temp = try TempStore()
        let store = temp.store
        let p = try store.addProject(Project(name: "P", repoPath: temp.dir.path)).id!
        let f = try store.createFeature(projectId: p, title: "T", acceptance: "- works").id!
        try store.addNote(featureId: f, author: "claude:s1", kind: .progress, body: "half way")
        let run = try store.addRun(Run(featureId: f, sessionId: "s1", worktreeName: "feat-1-t", workingDirectory: temp.dir.path))
        try store.setTerminalId(runId: run.id!, terminalId: "term-1")

        let detail = try #require(try store.detail(featureId: f))
        #expect(detail.project.id == p)
        #expect(detail.notes.map(\.body) == ["half way"])
        #expect(detail.notes.first?.isFromClaude == true)
        #expect(detail.runs.first?.ghosttyTerminalId == "term-1")
        #expect(detail.contract.acceptance == "- works")
        #expect(try store.latestRuns()[f]?.sessionId == "s1")
        #expect(try store.lastNoteDates()[f] != nil)

        try store.deleteProject(id: p)
        #expect(try store.feature(id: f) == nil)
        #expect(try store.runs(featureId: f).isEmpty)
        #expect(throws: StoreError.noSuchFeature(f)) { try store.addNote(featureId: f, author: "u", body: "x") }
    }

    @Test func slugAndWorktreeName() {
        var f = Feature(id: 12, projectId: 1, title: "Add Dark-mode (v2) — & more!!")
        #expect(f.slug == "add-dark-mode-v2-more")
        #expect(f.worktreeName == "feat-12-add-dark-mode-v2-more")
        f.title = "!!!"
        #expect(f.slug == "feature")
        f.title = String(repeating: "abc ", count: 30)
        #expect(f.slug.count <= 40)
        #expect(!f.slug.hasSuffix("-"))
    }

    @Test func databaseLocationHonoursEnvironment() {
        #expect(DatabaseLocation.path(environment: ["FOREMAN_DB": "/tmp/x.db"]) == "/tmp/x.db")
        #expect(DatabaseLocation.path(environment: ["FOREMAN_DB": ""]).hasSuffix("Application Support/Foreman/foreman.db"))
    }

    @Test func watcherSeesCommitsFromAnotherStore() async throws {
        let temp = try TempStore()
        // A second FeatureStore on the same file stands in for another process.
        let other = try FeatureStore(path: temp.store.path)
        let watcher = try ChangeWatcher(store: temp.store)
        let before = try watcher.dataVersion()
        try other.addProject(Project(name: "P", repoPath: temp.dir.path))
        #expect(try watcher.dataVersion() != before)

        let stream = watcher.changes(every: .milliseconds(20))
        let waiter = Task {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next() != nil
        }
        try await Task.sleep(for: .milliseconds(60))
        try other.addProject(Project(name: "Q", repoPath: temp.dir.path + "/q"))
        #expect(await waiter.value)
    }
}

@Suite struct ReviewFixTests {
    @Test func onlyIfGuardsAgainstStaleReads() throws {
        let temp = try TempStore()
        let store = temp.store
        let p = try store.addProject(Project(name: "P", repoPath: temp.dir.path, doneKind: .manual)).id!
        let f = try store.createFeature(projectId: p, title: "T", status: .review).id!
        try store.updateFeature(id: f, FeatureChange(status: .dropped), author: "user")
        #expect(throws: StoreError.precondition(f)) {
            try store.updateFeature(
                id: f, FeatureChange(status: .done), author: "foreman", onlyIf: { $0.status == .review })
        }
        #expect(try store.feature(id: f)?.status == .dropped)
    }

    @Test func noteWithoutStatusChangeIsKeptAsPlainNote() throws {
        let temp = try TempStore()
        let store = temp.store
        let p = try store.addProject(Project(name: "P", repoPath: temp.dir.path)).id!
        let f = try store.createFeature(projectId: p, title: "T").id!
        try store.updateFeature(id: f, FeatureChange(branch: "b", statusNote: "pushed the branch"), author: "claude")
        let notes = try store.notes(featureId: f)
        #expect(notes.map(\.kind) == [.note])
        #expect(notes.map(\.body) == ["pushed the branch"])
    }

    @Test func prContractNeedsAWebURLAndMergeForDone() throws {
        let contract = DoneContract(kind: .pr, checklist: "")
        var feature = Feature(projectId: 1, title: "x")
        for bad in ["\n", "  ", "not a url", "ftp://host/x", "https://"] {
            feature.prUrl = bad
            #expect(throws: DoneContractViolation.missingPullRequest(status: .review)) {
                try contract.validate(moving: feature, to: .review)
            }
        }
        feature.prUrl = "https://github.com/o/r/pull/3\n"
        try contract.validate(moving: feature, to: .review)
        #expect(throws: DoneContractViolation.pullRequestNotMerged) { try contract.validate(moving: feature, to: .done) }
        feature.prState = .merged
        try contract.validate(moving: feature, to: .done)
    }

    @Test func endRunWritesOnceAndNotesOnlyInProgressFeatures() throws {
        let temp = try TempStore()
        let store = temp.store
        let p = try store.addProject(Project(name: "P", repoPath: temp.dir.path)).id!
        let working = try store.createFeature(projectId: p, title: "W", status: .inProgress).id!
        let reviewing = try store.createFeature(projectId: p, title: "R", status: .review).id!
        let run = try store.addRun(Run(featureId: working, sessionId: "s1", workingDirectory: temp.dir.path))
        let other = try store.addRun(Run(featureId: reviewing, sessionId: "s2", workingDirectory: temp.dir.path))

        let note = try store.endRun(runId: run.id!, author: "foreman", noteIfInProgress: "ended")
        #expect(note?.body == "ended")
        #expect(note?.author == "foreman")
        #expect(try store.runs(featureId: working).first?.endedAt != nil)
        #expect(try store.endRun(runId: run.id!, author: "foreman", noteIfInProgress: "ended") == nil)
        #expect(try store.notes(featureId: working).map(\.body) == ["ended"])

        #expect(try store.endRun(runId: other.id!, author: "foreman", noteIfInProgress: "ended") == nil)
        #expect(try store.runs(featureId: reviewing).first?.endedAt != nil)
        #expect(try store.notes(featureId: reviewing).isEmpty)
    }
}
