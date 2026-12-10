import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

/// A fixture's text (`Fixtures/<name>.json`): real or realistic `gh` output.
func fixture(_ name: String) throws -> String {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try String(contentsOf: url, encoding: .utf8)
}

@Suite struct GitHubCLIMergerParsingTests {
    @Test func parsesABlockedPRWithPassingChecks() throws {
        let status = try GitHubCLIMerger.parseStatus(try fixture("pr-view-blocked"), url: "u")
        #expect(status.url == "https://github.com/cli/cli/pull/15302")
        #expect(status.number == 15302)
        #expect(status.title == "chore(deps): Bump golang.org/x/sys from 0.50.0 to 0.51.0")
        #expect(status.state == .open)
        #expect(!status.isDraft)
        #expect(status.baseRefName == "trunk")
        #expect(status.headRefOid == "157a837d8a92371710947e0d0127353e04c5b7a8")
        #expect(status.shortHead == "157a837")
        #expect(status.mergeable == .mergeable)
        #expect(status.mergeStateStatus == .blocked)
        #expect(status.reviewDecision == .reviewRequired)
        #expect(status.checks == PRChecks(passed: 4))
        #expect(status.checks.state == .passing)
        #expect(status.autoMerge == nil)
        #expect(!status.isConflicting)
        // Not in gh pr view's JSON: filled from GraphQL.
        #expect(!status.isMergeQueueEnabled)
    }

    @Test func countsCheckRunsAndStatusContexts() throws {
        let status = try GitHubCLIMerger.parseStatus(try fixture("pr-view-mixed-checks"), url: "u")
        // build + deploy (skipped) + ci/circleci passed; test failed; e2e (in progress) + coverage (pending) pending.
        #expect(status.checks == PRChecks(passed: 3, failed: 1, pending: 2, failing: ["test"]))
        #expect(status.checks.state == .failing)
        #expect(status.checks.summary == "1 failed (test)")
        #expect(status.reviewDecision == .approved)
        #expect(status.mergeStateStatus == .unstable)
    }

    @Test func readsAutoMergeAfterLoginShellNoise() throws {
        let status = try GitHubCLIMerger.parseStatus(try fixture("pr-view-auto-merge"), url: "u")
        let auto = try #require(status.autoMerge)
        #expect(auto.method == .squash)
        #expect(auto.enabledBy == "octocat")
        #expect(auto.enabledAt == ISO8601DateFormatter().date(from: "2026-12-09T15:30:00Z"))
        #expect(status.checks == PRChecks(pending: 1))
        #expect(status.checks.state == .pending)
    }

    @Test func readsConflictsAndAnEmptyReviewDecision() throws {
        let status = try GitHubCLIMerger.parseStatus(try fixture("pr-view-conflicting"), url: "u")
        #expect(status.mergeable == .conflicting)
        #expect(status.mergeStateStatus == .dirty)
        #expect(status.isConflicting)
        #expect(status.reviewDecision == nil)
        #expect(status.checks.state == .none)
    }

    @Test func readsAMergedPR() throws {
        let status = try GitHubCLIMerger.parseStatus(try fixture("pr-view-merged"), url: "u")
        #expect(status.state == .merged)
        #expect(status.mergeable == .unknown)
    }

    @Test func rejectsOutputThatIsNotAPR() {
        #expect(throws: PRCheckError.unexpectedOutput(url: "u", output: "{\"state\":\"OPEN\"}")) {
            try GitHubCLIMerger.parseStatus("{\"state\":\"OPEN\"}", url: "u")
        }
    }

    @Test func readsMergeQueueFlagsAndRepoSettings() throws {
        let flags = try #require(GitHubCLIMerger.parseMergeQueue(try fixture("graphql-merge-queue")))
        #expect(flags.enabled && flags.inQueue)
        #expect(GitHubCLIMerger.parseMergeQueue("{\"errors\":[{\"message\":\"nope\"}]}") == nil)

        let repo = try GitHubCLIMerger.parseRepoSettings(try fixture("repo-view"), url: "u")
        #expect(repo.allowedMethods == [.squash, .rebase])
        #expect(repo.deleteBranchOnMerge)
        #expect(repo.method(preferring: .merge) == .squash)
        #expect(repo.method(preferring: .rebase) == .rebase)
        #expect(repo.method(preferring: nil) == .squash)
    }
}

@Suite struct GitHubCLIMergerCommandTests {
    let url = "https://github.com/o/r/pull/42"
    let head = "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567"

    @Test func mergeAlwaysMatchesTheHeadCommit() throws {
        let plain = try GitHubCLIMerger.mergeCommand(MergeRequest(url: url, method: .squash, headRefOid: head))
        #expect(plain == "cd / && gh pr merge '\(url)' --squash --match-head-commit \(head)")
        let all = try GitHubCLIMerger.mergeCommand(
            MergeRequest(url: url, method: .rebase, headRefOid: head, deleteBranch: true, auto: true))
        #expect(all == "cd / && gh pr merge '\(url)' --rebase --match-head-commit \(head) --delete-branch --auto")
        // A merge queue sets the method itself.
        let queued = try GitHubCLIMerger.mergeCommand(MergeRequest(url: url, method: nil, headRefOid: head))
        #expect(queued == "cd / && gh pr merge '\(url)' --match-head-commit \(head)")
    }

    @Test func refusesToMergeWithoutAKnownHead() {
        for bad in ["", "main", "abc; rm -rf ~", "zzzzzzzz"] {
            #expect(throws: MergeFailure.self) {
                try GitHubCLIMerger.mergeCommand(MergeRequest(url: "u", method: .squash, headRefOid: bad))
            }
        }
    }

    @Test func quotesHostileURLs() throws {
        let hostile = "https://x/pull/1'; rm -rf ~; echo '"
        let line = try GitHubCLIMerger.mergeCommand(MergeRequest(url: hostile, method: .merge, headRefOid: head))
        let words = try shellWords(String(line.dropFirst("cd / && ".count)))
        #expect(words == ["gh", "pr", "merge", hostile, "--merge", "--match-head-commit", head])
        #expect(try shellWords(String(GitHubCLIMerger.disableAutoCommand(prUrl: hostile).dropFirst("cd / && ".count)))
            == ["gh", "pr", "merge", hostile, "--disable-auto"])
    }

    @Test func viewQueueAndRepoCommands() throws {
        let view = GitHubCLIMerger.viewCommand(prUrl: url)
        #expect(view.hasPrefix("cd / && gh pr view '\(url)' --json "))
        for field in ["mergeable", "mergeStateStatus", "reviewDecision", "statusCheckRollup", "headRefOid", "autoMergeRequest"] {
            #expect(view.contains(field))
        }
        let queue = try shellWords(String(GitHubCLIMerger.mergeQueueCommand(prUrl: url).dropFirst("cd / && ".count)))
        #expect(queue.prefix(3) == ["gh", "api", "graphql"])
        #expect(queue.contains("url=\(url)"))
        #expect(queue.contains { $0.hasPrefix("query=") && $0.contains("isMergeQueueEnabled") })

        #expect(GitHubCLIMerger.repoURL(ofPullRequest: url) == "https://github.com/o/r")
        #expect(GitHubCLIMerger.repoURL(ofPullRequest: "https://github.com/o/r") == nil)
        #expect(GitHubCLIMerger.repoCommand(.pullRequest(url: url))
            == "cd / && gh repo view 'https://github.com/o/r' --json squashMergeAllowed,mergeCommitAllowed,rebaseMergeAllowed,deleteBranchOnMerge")
        #expect(GitHubCLIMerger.repoCommand(.checkout(path: "/Users/me/My Repo"))
            == "cd '/Users/me/My Repo' && gh repo view --json squashMergeAllowed,mergeCommitAllowed,rebaseMergeAllowed,deleteBranchOnMerge")
    }

    @Test func mergeStatusCombinesViewAndGraphQL() async throws {
        let view = try fixture("pr-view-blocked")
        let queue = try fixture("graphql-merge-queue")
        let merger = GitHubCLIMerger { command in
            ProcessOutput(status: 0, stdout: command.contains("graphql") ? queue : view, stderr: "")
        }
        let status = try await merger.mergeStatus(of: url)
        #expect(status.isMergeQueueEnabled && status.isInMergeQueue)
        #expect(status.number == 15302)

        // An old GitHub without the merge-queue fields: no queue, the rest still works.
        let old = GitHubCLIMerger { command in
            command.contains("graphql")
                ? ProcessOutput(status: 1, stdout: "", stderr: "Field 'isMergeQueueEnabled' doesn't exist")
                : ProcessOutput(status: 0, stdout: view, stderr: "")
        }
        #expect(try await !old.mergeStatus(of: url).isMergeQueueEnabled)
    }

    @Test func mergeFailuresCarryGhsReason() async throws {
        let headMoved = GitHubCLIMerger { _ in
            ProcessOutput(
                status: 1, stdout: "",
                stderr: "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)\n")
        }
        await #expect(throws: MergeFailure(
            reason: .headMoved,
            message: "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)")
        ) {
            try await headMoved.merge(MergeRequest(url: url, method: .squash, headRefOid: head))
        }
        let ok = GitHubCLIMerger { _ in ProcessOutput(status: 0, stdout: "", stderr: "") }
        try await ok.merge(MergeRequest(url: url, method: .squash, headRefOid: head))
        try await ok.disableAutoMerge(prUrl: url)
    }

    @Test(arguments: [
        ("GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)", MergeFailure.Reason.headMoved),
        ("X Pull request o/r#1 is not mergeable: the merge commit cannot be cleanly created.", .conflicts),
        ("X Pull request o/r#1 is not mergeable: the head branch is not up to date with the base branch.", .conflicts),
        ("X Pull request o/r#1 is not mergeable: the base branch policy prohibits the merge.", .checksFailing),
        ("GraphQL: Required status check \"test\" is failing. (mergePullRequest)", .checksFailing),
        ("GraphQL: At least 1 approving review is required by reviewers with write access. (mergePullRequest)", .reviewRequired),
        ("GraphQL: sjm does not have the correct permissions to execute `MergePullRequest` (mergePullRequest)", .notPermitted),
        ("HTTP 502: Bad Gateway", .other),
    ])
    func classifiesGhMessages(message: String, reason: MergeFailure.Reason) {
        #expect(MergeFailure(ghMessage: message).reason == reason)
    }

    @Test func suggestsASendBackNote() {
        #expect(MergeFailure(reason: .conflicts, message: "").sendBackNote(base: "main") == "Rebase onto main and resolve conflicts")
        #expect(MergeFailure(reason: .checksFailing, message: "").sendBackNote(base: "main") == "Fix the failing checks")
        #expect(MergeFailure(reason: .headMoved, message: "").sendBackNote(base: "main") == "")
        #expect(MergeFailure(ghMessage: "  \n").message == "gh exited without saying why.")
    }
}

@MainActor
@Suite struct MergeCoordinatorTests {
    let temp: TempStore
    let launcher = FakeLauncher()
    let prs = FakePRChecker()
    let merger = FakePRMerger()
    let coordinator: ExecutionCoordinator
    let url = "https://github.com/o/r/pull/42"
    let head = "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567"

    init() throws {
        temp = try TempStore()
        coordinator = ExecutionCoordinator(store: temp.store, launcher: launcher, prChecker: prs, merger: merger)
        coordinator.trustCheck = { _ in true }
    }

    var store: FeatureStore { temp.store }

    /// A feature in review with an open PR, both in the store and in the fakes.
    func reviewFeature(
        method: MergeMethod? = nil, deletesBranch: Bool = false, status: PRMergeStatus? = nil
    ) async throws -> Int64 {
        let project = try store.addProject(
            Project(
                name: "Alpha", repoPath: temp.dir.appendingPathComponent("alpha").path, useWorktree: false,
                mergeMethod: method, mergeDeletesBranch: deletesBranch))
        let id = try store.createFeature(projectId: project.id!, title: "Add dark mode", status: .inProgress).id!
        try store.updateFeature(id: id, FeatureChange(status: .review, prUrl: url), author: "claude")
        await prs.set(url, .open)
        await merger.set(status ?? PRMergeStatus(url: url, number: 42, title: "Add dark mode", state: .open, headRefOid: head))
        return id
    }

    /// When gh merges, GitHub (and so the PR checker) reports it merged.
    func mergesForReal() async {
        await merger.setOnMerge { [prs] request in
            await prs.set(request.url, .merged)
            return PRMergeStatus(url: request.url, number: 42, title: "Add dark mode", state: .merged, headRefOid: request.headRefOid)
        }
    }

    @Test func mergeMovesTheFeatureToDoneAtOnce() async throws {
        let id = try await reviewFeature(method: .rebase, deletesBranch: true)
        await mergesForReal()

        let prep = try await coordinator.prepareMerge(featureId: id)
        #expect(prep.defaultMethod == .rebase)
        #expect(prep.deleteBranchByDefault)
        #expect(prep.refusal == nil)
        #expect(prep.liveSessionWarning == nil)
        let outcome = try await coordinator.merge(prep, options: prep.defaultOptions)

        #expect(outcome == .merged(.rebase))
        #expect(await merger.requests == [
            MergeRequest(url: url, method: .rebase, headRefOid: head, deleteBranch: true, auto: false)
        ])
        // No poll needed: the merge refreshed the PR state through the usual path.
        let feature = try #require(try store.feature(id: id))
        #expect(feature.status == .done)
        #expect(feature.prState == .merged)
        let notes = try store.notes(featureId: id)
        let merged = try #require(notes.first { $0.body == "Merged via Foreman (rebase)" })
        #expect(merged.author == "user")
        #expect(notes.last?.kind == .status)
        #expect(notes.last?.author == "foreman")
        #expect(notes.last?.body == "Review → Done: pull request merged")
        #expect(coordinator.pendingMerges.isEmpty)
    }

    @Test func mergeMatchesTheHeadThatWasShown() async throws {
        let id = try await reviewFeature()
        let prep = try await coordinator.prepareMerge(featureId: id)
        // A session pushes after the confirmation was shown, and GitHub refuses the stale head.
        await merger.set(PRMergeStatus(url: url, number: 42, title: "Add dark mode", state: .open, headRefOid: "1111111111111111111111111111111111111111"))
        await merger.setFailure(MergeFailure(ghMessage: "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)"))

        await #expect(throws: MergeFailure.self) {
            try await coordinator.merge(prep, options: MergeOptions(method: .squash))
        }
        do {
            try await coordinator.merge(prep, options: MergeOptions(method: .squash))
        } catch let failure as MergeFailure {
            #expect(failure.reason == .headMoved)
            #expect(failure.errorDescription?.contains("nothing was merged") == true)
        }
        #expect(await merger.requests.allSatisfy { $0.headRefOid == head })
        let feature = try #require(try store.feature(id: id))
        #expect(feature.status == .review)
        #expect(try !store.notes(featureId: id).contains { $0.body.contains("Merged via Foreman") })
        #expect(coordinator.merging.isEmpty)
    }

    @Test func conflictsFailWithASendBackSuggestion() async throws {
        let status = PRMergeStatus(
            url: url, number: 42, title: "Add dark mode", state: .open, baseRefName: "develop", headRefOid: head,
            mergeable: .conflicting, mergeStateStatus: .dirty)
        let id = try await reviewFeature(status: status)
        await merger.setFailure(MergeFailure(ghMessage: "X Pull request o/r#42 is not mergeable: the merge commit cannot be cleanly created."))

        let prep = try await coordinator.prepareMerge(featureId: id)
        #expect(prep.suggestedSendBackNote == "Rebase onto develop and resolve conflicts")
        do {
            try await coordinator.merge(prep, options: prep.defaultOptions)
            Issue.record("merged a conflicting PR")
        } catch let failure as MergeFailure {
            #expect(failure.reason == .conflicts)
            #expect(failure.sendBackNote(base: prep.status.baseRefName) == "Rebase onto develop and resolve conflicts")
            #expect(failure.message.contains("cannot be cleanly created"))
        }
        #expect(try store.feature(id: id)?.status == .review)
    }

    @Test func autoMergeCanBeEnabledAndCancelled() async throws {
        let pending = PRMergeStatus(
            url: url, number: 42, title: "Add dark mode", state: .open, headRefOid: head, mergeStateStatus: .blocked,
            checks: PRChecks(passed: 1, pending: 2))
        let id = try await reviewFeature(method: .squash, deletesBranch: true, status: pending)
        await merger.setOnMerge { request in
            var next = pending
            next.autoMerge = PRAutoMerge(method: request.method)
            return next
        }

        let prep = try await coordinator.prepareMerge(featureId: id)
        // Checks are pending: auto-merge is what the confirmation starts with.
        #expect(prep.defaultOptions == MergeOptions(method: .squash, deleteBranch: true, auto: true))
        let outcome = try await coordinator.merge(prep, options: prep.defaultOptions)

        #expect(outcome == .autoMergeEnabled(.squash))
        // Nothing merges now, so no branch is deleted now.
        #expect(await merger.requests.last == MergeRequest(url: url, method: .squash, headRefOid: head, deleteBranch: false, auto: true))
        #expect(try store.feature(id: id)?.status == .review)
        #expect(coordinator.pendingMerges[id] == .autoMerge(.squash))
        #expect(try store.notes(featureId: id).last?.body == "Auto-merge enabled via Foreman (squash)")
        #expect(try store.notes(featureId: id).last?.author == "user")

        // The confirmation, opened again, knows auto-merge is on.
        let again = try await coordinator.prepareMerge(featureId: id)
        #expect(again.hasAutoMerge)

        try await coordinator.cancelAutoMerge(featureId: id)
        #expect(await merger.disabled == [url])
        #expect(coordinator.pendingMerges[id] == nil)
        #expect(try store.notes(featureId: id).last?.body == "Auto-merge cancelled via Foreman")
        #expect(try await !coordinator.prepareMerge(featureId: id).hasAutoMerge)
    }

    @Test func mergeQueueReposShowQueuedUntilGitHubMerges() async throws {
        let queueRepo = PRMergeStatus(
            url: url, number: 42, title: "Add dark mode", state: .open, headRefOid: head, isMergeQueueEnabled: true)
        let id = try await reviewFeature(method: .rebase, deletesBranch: true, status: queueRepo)
        await merger.setOnMerge { _ in
            var next = queueRepo
            next.isInMergeQueue = true
            return next
        }

        let prep = try await coordinator.prepareMerge(featureId: id)
        let outcome = try await coordinator.merge(prep, options: prep.defaultOptions)

        #expect(outcome == .queued)
        // The queue sets the method; nothing merges now, so no branch deletion either.
        #expect(await merger.requests.last == MergeRequest(url: url, method: nil, headRefOid: head))
        #expect(coordinator.pendingMerges[id] == .queued)
        #expect(try store.feature(id: id)?.status == .review)
        #expect(try store.notes(featureId: id).last?.body == "Added to the merge queue via Foreman")
        #expect(try await coordinator.prepareMerge(featureId: id).refusal == "This pull request is already in the merge queue.")

        // The queue merges it: the pending check (every 20 s, not 5 min) moves it to done.
        await prs.set(url, .merged)
        await coordinator.refreshPendingMerges()
        #expect(try store.feature(id: id)?.status == .done)
        #expect(coordinator.pendingMerges.isEmpty)
    }

    @Test func aFeatureThatChangedSinceTheConfirmationIsNotMerged() async throws {
        let id = try await reviewFeature()
        let prep = try await coordinator.prepareMerge(featureId: id)
        try store.updateFeature(id: id, FeatureChange(status: .inProgress), author: "user")

        await #expect(throws: MergeError.changed(featureId: id)) {
            try await coordinator.merge(prep, options: prep.defaultOptions)
        }
        #expect(await merger.requests.isEmpty)
    }

    @Test func onlyReviewFeaturesWithAPRCanBePrepared() async throws {
        let project = try store.addProject(Project(name: "Beta", repoPath: temp.dir.appendingPathComponent("beta").path))
        let ready = try store.createFeature(projectId: project.id!, title: "Ready", status: .ready).id!
        await #expect(throws: MergeError.notInReview(featureId: ready)) { try await coordinator.prepareMerge(featureId: ready) }
        let manual = try store.addProject(
            Project(name: "Gamma", repoPath: temp.dir.appendingPathComponent("gamma").path, doneKind: .manual))
        let noPR = try store.createFeature(projectId: manual.id!, title: "No PR", status: .review).id!
        await #expect(throws: MergeError.noPullRequest(featureId: noPR)) { try await coordinator.prepareMerge(featureId: noPR) }

        let unavailable = ExecutionCoordinator(store: store, launcher: launcher, prChecker: prs)
        await #expect(throws: MergeError.unavailable) { try await unavailable.prepareMerge(featureId: ready) }
    }

    @Test func aPRMergedElsewhereMovesToDoneWhenPrepared() async throws {
        let id = try await reviewFeature()
        await merger.set(PRMergeStatus(url: url, number: 42, title: "Add dark mode", state: .merged, headRefOid: head))
        await prs.set(url, .merged)

        let prep = try await coordinator.prepareMerge(featureId: id)
        #expect(prep.refusal == "This pull request is already merged.")
        #expect(try store.feature(id: id)?.status == .done)
    }

    @Test func warnsWhileTheSessionIsLive() async throws {
        let id = try await reviewFeature()
        try await coordinator.execute(featureId: id)
        let run = try #require(try store.runs(featureId: id).last?.id)

        let prep = try await coordinator.prepareMerge(featureId: id)
        #expect(prep.liveSessionWarning == "Session #\(run) is still running and may push more commits.")
    }

    @Test func anOpenSessionIdleAtItsPromptIsNoWarning() async throws {
        let id = try await reviewFeature()
        try await coordinator.execute(featureId: id)
        let run = try #require(try store.runs(featureId: id).last)
        let projects = temp.dir.appendingPathComponent("projects")
        let transcript = projects.appendingPathComponent("-alpha/\(run.sessionId).jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        coordinator.usageReader = TranscriptUsageReader(projectsDirectory: projects)

        func record(_ type: String, stop: String? = nil) -> String {
            let reason = stop.map { #","stop_reason":"\#($0)""# } ?? ""
            return #"{"type":"\#(type)","message":{"content":[{"type":"text","text":"x"}]\#(reason)}}"# + "\n"
        }
        try Data((record("user") + record("assistant", stop: "tool_use")).utf8).write(to: transcript)
        #expect(try await coordinator.prepareMerge(featureId: id).liveSessionRunId == run.id, "mid-turn")

        try Data((record("user") + record("assistant", stop: "end_turn")).utf8).write(to: transcript)
        #expect(try await coordinator.prepareMerge(featureId: id).liveSessionWarning == nil, "turn over")

        try FileManager.default.removeItem(at: transcript)
        #expect(try await coordinator.prepareMerge(featureId: id).liveSessionRunId == run.id, "can't tell")
    }

    @Test func theDefaultMethodIsOneTheRepoAllows() async throws {
        let id = try await reviewFeature(method: .merge)
        await merger.setRepo(RepoMergeSettings(allowedMethods: [.rebase, .squash]))
        let prep = try await coordinator.prepareMerge(featureId: id)
        #expect(prep.repo.allowedMethods == [.squash, .rebase])
        #expect(prep.defaultMethod == .squash)
        #expect(await merger.repoQueries == [.pullRequest(url: url)])
    }
}
