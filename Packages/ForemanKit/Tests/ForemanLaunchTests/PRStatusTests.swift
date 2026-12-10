import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

@Suite struct GitHubCLIStatusCheckerTests {
    static let command = "gh pr view 'https://github.com/o/r/pull/1' --json state,statusCheckRollup,reviewDecision,mergeable,baseRefName"

    @Test func commandLineQuotesTheURL() {
        #expect(GitHubCLIStatusChecker.commandLine(prUrl: "https://github.com/o/r/pull/1") == Self.command)
        #expect(GitHubCLIStatusChecker.commandLine(prUrl: "x'; rm -rf ~")
                == "gh pr view 'x'\\''; rm -rf ~' --json state,statusCheckRollup,reviewDecision,mergeable,baseRefName")
    }

    @Test func runsGhAndParsesItsOutput() async throws {
        let commands = ScriptLog()
        let failing = try fixture("pr-checks-failing")
        let checker = GitHubCLIStatusChecker { command in
            _ = commands.append(command)
            return ProcessOutput(status: 0, stdout: failing + "\n", stderr: "")
        }
        let status = try await checker.status(of: "https://github.com/o/r/pull/1")
        #expect(status.state == .open)
        #expect(status.signals == PRSignals(checks: .failing, reviewDecision: .changesRequested))
        #expect(commands.scripts == [Self.command])
    }

    @Test func passingFixture() throws {
        let status = try GitHubCLIStatusChecker.parse(fixture("pr-checks-passing"), url: "u")
        // Skipped and neutral runs count as passing.
        #expect(status == PRStatus(state: .open, checks: .passing, reviewDecision: .approved))
    }

    @Test func failingFixtureNamesEachFailedCheckOnce() throws {
        let status = try GitHubCLIStatusChecker.parse(fixture("pr-checks-failing"), url: "u")
        // A failure wins over checks that are still running; the job that failed twice is named once.
        #expect(status.state == .open)
        #expect(status.signals == PRSignals(checks: .failing, reviewDecision: .changesRequested))
        #expect(status.failingChecks == ["Review Gate / reviewers", "Lint / lint"])
    }

    @Test func pendingFixture() throws {
        let status = try GitHubCLIStatusChecker.parse(fixture("pr-checks-pending"), url: "u")
        // Queued and in-progress runs (empty conclusion, zero completedAt) are pending; "" is no review decision.
        #expect(status == PRStatus(state: .open, checks: .pending, reviewDecision: nil))
    }

    @Test func statusContexts() throws {
        let pending = try GitHubCLIStatusChecker.parse(fixture("pr-checks-status-contexts-pending"), url: "u")
        // REVIEW_REQUIRED is kept (the merge confirmation shows it), but it isn't a transition worth a note.
        #expect(pending == PRStatus(state: .open, checks: .pending, reviewDecision: .reviewRequired))
        #expect(ExecutionCoordinator.reviewProblem(was: PRSignals(), now: pending) == nil)

        let failing = try GitHubCLIStatusChecker.parse(fixture("pr-checks-status-contexts-failing"), url: "u")
        #expect(failing.signals.checks == .failing)
        #expect(failing.failingChecks == ["ci/e2e", "ci/unit"])
    }

    @Test func noChecksIsNil() throws {
        let status = try GitHubCLIStatusChecker.parse(fixture("pr-checks-merged-none"), url: "u")
        #expect(status == PRStatus(state: .merged, checks: nil, reviewDecision: nil))
    }

    /// Older replies (just `state`) and lines a login shell prints before gh's JSON still parse.
    @Test func toleratesNoiseAndMissingFields() throws {
        for (json, state) in [("{\"state\":\"OPEN\"}", PRState.open), ("{\"state\":\"MERGED\"}", .merged),
                              ("motd line\n{\"state\": \"CLOSED\"}\n", .closed)] {
            #expect(try GitHubCLIStatusChecker.parse(json, url: "u") == PRStatus(state: state))
        }
        let noisy = try GitHubCLIStatusChecker.parse("Welcome back\n" + fixture("pr-checks-passing"), url: "u")
        #expect(noisy.signals.checks == .passing)
        // Pretty-printed (as gh prints to a terminal) parses too.
        let pretty = "{\n  \"reviewDecision\": \"APPROVED\",\n  \"state\": \"OPEN\",\n  \"statusCheckRollup\": []\n}\n"
        #expect(try GitHubCLIStatusChecker.parse(pretty, url: "u") == PRStatus(state: .open, checks: nil, reviewDecision: .approved))
    }

    /// `CONFLICTING` and `MERGEABLE` say whether the PR conflicts; `UNKNOWN` (GitHub still working it out) says nothing.
    @Test func mergeabilityAndBaseBranch() throws {
        func parse(_ mergeable: String) throws -> PRStatus {
            try GitHubCLIStatusChecker.parse(
                "{\"state\":\"OPEN\",\"mergeable\":\"\(mergeable)\",\"baseRefName\":\"develop\"}", url: "u")
        }
        #expect(try parse("CONFLICTING") == PRStatus(state: .open, checks: nil, conflicting: true, baseBranch: "develop"))
        #expect(try parse("MERGEABLE").signals.conflicting == false)
        #expect(try parse("UNKNOWN").signals.conflicting == nil)
        #expect(try parse("UNKNOWN").baseBranch == "develop")
        #expect(try GitHubCLIStatusChecker.parse("{\"state\":\"OPEN\",\"baseRefName\":\"\"}", url: "u").baseBranch == nil)
    }

    @Test func failures() async throws {
        let failing = GitHubCLIStatusChecker { _ in ProcessOutput(status: 1, stdout: "", stderr: "no pull requests found\n") }
        await #expect(throws: PRCheckError.ghFailed(url: "u", status: 1, message: "no pull requests found\n")) {
            try await failing.status(of: "u")
        }
        let garbage = GitHubCLIStatusChecker { _ in ProcessOutput(status: 0, stdout: "{\"state\":\"DRAFTY\"}", stderr: "") }
        await #expect(throws: PRCheckError.self) { try await garbage.status(of: "u") }
    }
}

/// `refreshPRStates` records checks and review decisions, and notes transitions once.
@MainActor
@Suite struct PRSignalRefreshTests {
    let temp: TempStore
    let prs = FakePRChecker()
    let coordinator: ExecutionCoordinator
    let url = "https://github.com/o/r/pull/9"

    init() throws {
        temp = try TempStore()
        coordinator = ExecutionCoordinator(store: temp.store, launcher: FakeLauncher(), prChecker: prs)
        coordinator.trustCheck = { _ in true }
    }

    var store: FeatureStore { temp.store }

    func featureInReview(sendBack: Bool = false) throws -> Int64 {
        let p = try store.addProject(
            Project(name: "Alpha", repoPath: temp.dir.appendingPathComponent("Alpha").path, sendBackOnFailure: sendBack))
        let id = try store.createFeature(projectId: p.id!, title: "Thing", status: .inProgress).id!
        try store.updateFeature(id: id, FeatureChange(status: .review, branch: "b", prUrl: url), author: "claude")
        return id
    }

    /// Notes Foreman wrote that aren't status changes.
    func foremanNotes(_ id: Int64) throws -> [Note] {
        try store.notes(featureId: id).filter { $0.author == "foreman" && $0.kind == .note }
    }

    @Test func badgesFollowEachRefresh() async throws {
        let id = try featureInReview()
        await prs.set(url, PRStatus(state: .open, checks: .pending))
        await coordinator.refreshPRStates()
        var f = try #require(try store.feature(id: id))
        #expect(f.prState == .open)
        #expect(f.prChecks == .pending)
        #expect(f.prReviewDecision == nil)

        await prs.set(url, PRStatus(state: .open, checks: .passing, reviewDecision: .approved))
        await coordinator.refreshPRStates()
        f = try #require(try store.feature(id: id))
        #expect(f.prChecks == .passing)
        #expect(f.prReviewDecision == .approved)
        #expect(try foremanNotes(id).isEmpty)
        #expect(coordinator.lastError == nil)
    }

    @Test func oneNotePerTransitionNotPerPoll() async throws {
        let id = try featureInReview()
        await prs.set(url, PRStatus(state: .open, checks: .pending))
        await coordinator.refreshPRStates()

        let red = PRStatus(state: .open, checks: .failing, failingChecks: ["CI / test", "Lint / lint"])
        await prs.set(url, red)
        for _ in 0..<3 { await coordinator.refreshPRStates() }
        var notes = try foremanNotes(id)
        #expect(notes.count == 1)
        #expect(notes[0].body == "CI checks failing: CI / test, Lint / lint (\(url))")
        #expect(try store.feature(id: id)?.prChecks == .failing)

        // Still failing (another check now) and a review asking for changes: only the review is new.
        await prs.set(url, PRStatus(state: .open, checks: .failing, reviewDecision: .changesRequested, failingChecks: ["CI / test"]))
        await coordinator.refreshPRStates()
        await coordinator.refreshPRStates()
        notes = try foremanNotes(id)
        #expect(notes.count == 2)
        #expect(notes[1].body == "a reviewer requested changes (\(url))")

        // Green again, then red again: a new transition, a new note.
        await prs.set(url, PRStatus(state: .open, checks: .passing, reviewDecision: .changesRequested))
        await coordinator.refreshPRStates()
        await prs.set(url, red)
        await coordinator.refreshPRStates()
        await coordinator.refreshPRStates()
        notes = try foremanNotes(id)
        #expect(notes.count == 3)
        #expect(notes[2].body.hasPrefix("CI checks failing: CI / test, Lint / lint"))
        #expect(try store.feature(id: id)?.status == .review)
    }

    @Test func bothAtOnceMakeOneNote() async throws {
        let id = try featureInReview()
        await prs.set(url, PRStatus(state: .open, checks: .failing, reviewDecision: .changesRequested, failingChecks: ["build"]))
        await coordinator.refreshPRStates()
        await coordinator.refreshPRStates()
        #expect(try foremanNotes(id).map(\.body) == ["CI checks failing: build; a reviewer requested changes (\(url))"])
    }

    @Test func sendBackOnFailureMovesItToInProgressWithTheReason() async throws {
        let id = try featureInReview(sendBack: true)
        await prs.set(url, PRStatus(state: .open, checks: .failing, failingChecks: ["CI / test"]))
        await coordinator.refreshPRStates()
        await coordinator.refreshPRStates()

        let f = try #require(try store.feature(id: id))
        #expect(f.status == .inProgress)
        #expect(f.prChecks == .failing)
        let last = try #require(try store.notes(featureId: id).last)
        #expect(last.kind == .status)
        #expect(last.author == "foreman")
        #expect(last.body == "Review → In Progress: changes requested: CI checks failing: CI / test")
        #expect(try foremanNotes(id).isEmpty)
        // In progress, the second refresh still asks (for a merge or close) but writes nothing for an open PR.
        #expect(await prs.asked.count == 2)
        #expect(try store.notes(featureId: id).last == last)
    }

    @Test func sendBackIsOffByDefaultAndPersists() throws {
        let p = try store.addProject(Project(name: "Beta", repoPath: temp.dir.appendingPathComponent("Beta").path))
        #expect(!p.sendBackOnFailure)
        var edited = p
        edited.sendBackOnFailure = true
        try store.updateProject(edited)
        #expect(try store.project(id: p.id!)?.sendBackOnFailure == true)
    }

    @Test func passingOrApprovedWriteNoNote() async throws {
        let id = try featureInReview(sendBack: true)
        await prs.set(url, PRStatus(state: .open, checks: .passing, reviewDecision: .approved))
        await coordinator.refreshPRStates()
        #expect(try store.feature(id: id)?.status == .review)
        #expect(try foremanNotes(id).isEmpty)
    }

    @Test func aNewPRURLForgetsTheOldPRsSignals() throws {
        let id = try featureInReview()
        try store.updateFeature(
            id: id,
            FeatureChange(
                prState: .open, prSignals: PRSignals(checks: .failing, reviewDecision: .changesRequested, conflicting: true)),
            author: "foreman")
        // The same URL again keeps them.
        try store.updateFeature(id: id, FeatureChange(prUrl: url), author: "claude")
        #expect(try store.feature(id: id)?.prChecks == .failing)

        try store.updateFeature(id: id, FeatureChange(prUrl: "https://github.com/o/r/pull/10"), author: "claude")
        let f = try #require(try store.feature(id: id))
        #expect(f.prState == nil)
        #expect(f.prChecks == nil)
        #expect(f.prReviewDecision == nil)
        #expect(f.prConflicting == nil)
    }

    /// Sent back for changes, then merged on GitHub without returning to review: the poll still finds the merge.
    @Test func aPRMergedWhileInProgressMovesToDone() async throws {
        let id = try featureInReview()
        try store.updateFeature(id: id, FeatureChange(status: .inProgress, statusNote: "merge conflicts"), author: "user")
        await prs.set(url, .merged)
        await coordinator.refreshPRStates()

        let f = try #require(try store.feature(id: id))
        #expect(f.status == .done)
        #expect(f.prState == .merged)
        #expect(try store.notes(featureId: id).last?.body == "In Progress → Done: pull request merged")
        #expect(coordinator.lastError == nil)
    }

    /// In progress, an open PR is the session's business: no badges, no notes, no status change.
    @Test func anOpenPRInProgressWritesNothing() async throws {
        let id = try featureInReview(sendBack: true)
        try store.updateFeature(id: id, FeatureChange(status: .inProgress), author: "user")
        let notesBefore = try store.notes(featureId: id).count
        await prs.set(url, PRStatus(state: .open, checks: .failing, reviewDecision: .changesRequested, failingChecks: ["x"]))
        await coordinator.refreshPRStates()

        let f = try #require(try store.feature(id: id))
        #expect(f.status == .inProgress)
        #expect(f.prState == nil)
        #expect(f.prChecks == nil)
        #expect(try store.notes(featureId: id).count == notesBefore)

        // Back in review, the failing checks are a transition like any other.
        try store.updateFeature(id: id, FeatureChange(status: .review), author: "claude")
        await coordinator.refreshPRStates()
        #expect(try store.feature(id: id)?.status == .inProgress)
        #expect(try store.notes(featureId: id).last?.body.hasPrefix("Review → In Progress: changes requested: CI checks failing: x") == true)
    }

    @Test func aPRClosedWhileInProgressIsNoted() async throws {
        let id = try featureInReview()
        try store.updateFeature(id: id, FeatureChange(status: .inProgress), author: "user")
        await prs.set(url, .closed)
        await coordinator.refreshPRStates()
        await coordinator.refreshPRStates()
        let f = try #require(try store.feature(id: id))
        #expect(f.status == .inProgress)
        #expect(f.prState == .closed)
        #expect(try foremanNotes(id).map(\.body) == ["The pull request was closed without merging: \(url)"])
    }

    /// Features without a PR, or not in review or in progress, aren't asked about.
    @Test func onlyFeaturesWithAPRInReviewOrInProgressAreChecked() async throws {
        let id = try featureInReview()
        let p = try #require(try store.feature(id: id)?.projectId)
        _ = try store.createFeature(projectId: p, title: "No PR", status: .inProgress)
        let ready = try store.createFeature(projectId: p, title: "Ready", status: .ready).id!
        try store.updateFeature(id: ready, FeatureChange(prUrl: "https://github.com/o/r/pull/77"), author: "user")
        await prs.set(url, .open)
        await coordinator.refreshPRStates()
        #expect(await prs.asked == [url])
    }

    @Test func closedIsNotedOnceEvenIfItsChecksChange() async throws {
        let id = try featureInReview()
        await prs.set(url, PRStatus(state: .closed, checks: .pending))
        await coordinator.refreshPRStates()
        await prs.set(url, PRStatus(state: .closed, checks: .failing, failingChecks: ["x"]))
        await coordinator.refreshPRStates()
        let f = try #require(try store.feature(id: id))
        #expect(f.prState == .closed)
        #expect(f.prChecks == .failing)
        #expect(try foremanNotes(id).map(\.body) == ["The pull request was closed without merging: \(url)"])
    }
}
