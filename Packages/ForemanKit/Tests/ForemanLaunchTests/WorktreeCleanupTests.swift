import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

/// A throwaway git repository with one commit on `main`, removed when the value goes away. Its git commands ignore
/// the user's global and system config, so signing or hooks there can't interfere.
final class TempRepo {
    let path: String

    init() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-repo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.path
        try git("init", "-q", "-b", "main")
        try write("README.md", "hello\n")
        try git("add", "README.md")
        try git("commit", "-q", "-m", "initial")
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    /// `git <arguments>` in `directory` (default: the main checkout); throws with stderr if it fails.
    @discardableResult
    func git(_ arguments: String..., in directory: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory ?? path] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        for key in ["GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME"] { environment[key] = "Foreman Tests" }
        for key in ["GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"] { environment[key] = "tests@example.invalid" }
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let output = out.fileHandleForReading.readDataToEndOfFile()
        let error = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GitCommandError(command: "git " + arguments.joined(separator: " "), message: String(decoding: error, as: UTF8.self))
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// Writes `contents` to `file` under `directory` (default: the main checkout).
    func write(_ file: String, _ contents: String, in directory: String? = nil) throws {
        try contents.write(toFile: ((directory ?? path) as NSString).appendingPathComponent(file), atomically: true, encoding: .utf8)
    }

    /// `git worktree add .claude/worktrees/<name> -b worktree-<name>`, as `claude --worktree <name>` does. Returns its path.
    @discardableResult
    func addWorktree(_ name: String) throws -> String {
        let path = WorktreeCleaner.path(repo: path, name: name)
        try git("worktree", "add", "-q", path, "-b", "worktree-\(name)")
        return path
    }

    /// Commits a new file in the worktree.
    func commit(in worktree: String, file: String = "work.txt") throws {
        try write(file, "work\n", in: worktree)
        try git("add", file, in: worktree)
        try git("commit", "-q", "-m", "work", in: worktree)
    }

    func branches() throws -> [String] {
        try git("branch", "--format=%(refname:short)").split(separator: "\n").map(String.init)
    }

    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
}

@Suite struct GitWorktreeParseTests {
    @Test func parsesPorcelain() {
        let text = """
            worktree /repo
            HEAD 1111111111111111111111111111111111111111
            branch refs/heads/main

            worktree /repo/.claude/worktrees/feat-1-a
            HEAD 2222222222222222222222222222222222222222
            branch refs/heads/worktree-feat-1-a
            locked being reviewed

            worktree /repo/.claude/worktrees/feat-2-b
            HEAD 3333333333333333333333333333333333333333
            detached
            prunable gitdir file points to non-existent location

            """
        let list = GitWorktree.parse(porcelain: text)
        #expect(list == [
            GitWorktree(path: "/repo", branch: "main"),
            GitWorktree(
                path: "/repo/.claude/worktrees/feat-1-a", branch: "worktree-feat-1-a", isLocked: true,
                lockReason: "being reviewed"),
            GitWorktree(path: "/repo/.claude/worktrees/feat-2-b", branch: nil, isPrunable: true),
        ])
    }

    @Test func dirtyReasonListsAFewFiles() {
        let lines = (1...7).map { " M file\($0).swift" }
        let text = WorktreeBlocker.dirty(lines).errorDescription ?? ""
        #expect(text.contains("M file1.swift, M file2.swift, M file3.swift, M file4.swift, M file5.swift and 2 more"))
    }
}

/// `WorktreeCleaner` against real worktrees of a temp repository.
@Suite struct WorktreeCleanerTests {
    let repo: TempRepo
    let cleaner = WorktreeCleaner()

    init() throws { repo = try TempRepo() }

    var project: Project { Project(id: 1, name: "Repo", repoPath: repo.path) }

    func feature(_ id: Int64 = 7, status: FeatureStatus = .done, prState: PRState? = nil) -> Feature {
        Feature(id: id, projectId: 1, title: "Thing", status: status, prState: prState)
    }

    func runs(_ name: String, featureId: Int64 = 7) -> [Run] {
        [Run(featureId: featureId, sessionId: "s", worktreeName: name, workingDirectory: repo.path)]
    }

    @Test func removesACleanWorktreeAndKeepsItsBranch() async throws {
        let path = try repo.addWorktree("feat-7-thing")
        try repo.commit(in: path)

        let report = try #require(
            await cleaner.cleanUp(
                feature: feature(), project: project, runs: runs("feat-7-thing"), hasSession: false, deleteBranch: false))

        #expect(report.removed)
        #expect(report.candidate.branch == "worktree-feat-7-thing")
        #expect(report.branch == .untouched)
        #expect(!repo.exists(path))
        #expect(try !repo.git("worktree", "list").contains("feat-7-thing"))
        #expect(try repo.branches().contains("worktree-feat-7-thing"))
        #expect(report.summary == "Removed worktree feat-7-thing.")
    }

    @Test func neverRemovesAWorktreeWithUncommittedChanges() async throws {
        let path = try repo.addWorktree("feat-7-thing")
        try repo.write("README.md", "changed\n", in: path)

        let report = try #require(
            await cleaner.cleanUp(
                feature: feature(), project: project, runs: runs("feat-7-thing"), hasSession: false, deleteBranch: true))

        #expect(report.blocker == .dirty([" M README.md"]))
        #expect(!report.removed)
        #expect(report.summary.contains("uncommitted changes (M README.md)"))
        #expect(repo.exists(path))
        #expect(try String(contentsOfFile: (path as NSString).appendingPathComponent("README.md"), encoding: .utf8) == "changed\n")
        #expect(try repo.branches().contains("worktree-feat-7-thing"))
    }

    @Test func neverRemovesAWorktreeWithUntrackedFiles() async throws {
        let path = try repo.addWorktree("feat-7-thing")
        try repo.write("scratch.txt", "notes\n", in: path)

        let report = try #require(
            await cleaner.cleanUp(
                feature: feature(), project: project, runs: runs("feat-7-thing"), hasSession: false, deleteBranch: false))

        #expect(report.blocker == .dirty(["?? scratch.txt"]))
        #expect(repo.exists((path as NSString).appendingPathComponent("scratch.txt")))
    }

    @Test func neverRemovesALiveSessionsWorktree() async throws {
        let path = try repo.addWorktree("feat-7-thing")

        let report = try #require(
            await cleaner.cleanUp(
                feature: feature(), project: project, runs: runs("feat-7-thing"), hasSession: true, deleteBranch: true))

        #expect(report.blocker == .liveSession)
        #expect(repo.exists(path))
    }

    @Test func unknownLivenessKeepsTheWorktree() async throws {
        let path = try repo.addWorktree("feat-7-thing")

        let report = try #require(
            await cleaner.cleanUp(
                feature: feature(), project: project, runs: runs("feat-7-thing"), hasSession: false,
                livenessError: "Ghostty scripting failed", deleteBranch: false))

        #expect(report.blocker == .livenessUnknown("Ghostty scripting failed"))
        #expect(repo.exists(path))
    }

    @Test func onlyClosedFeaturesAreCleanedUp() async throws {
        let path = try repo.addWorktree("feat-7-thing")

        let report = try #require(
            await cleaner.cleanUp(
                feature: feature(status: .review), project: project, runs: runs("feat-7-thing"), hasSession: false,
                deleteBranch: false))

        #expect(report.blocker == .notClosed(.review))
        #expect(repo.exists(path))
    }

    @Test func lockedWorktreesAreKept() async throws {
        let path = try repo.addWorktree("feat-7-thing")
        try repo.git("worktree", "lock", "--reason", "in use", path)

        let report = try #require(
            await cleaner.cleanUp(
                feature: feature(), project: project, runs: runs("feat-7-thing"), hasSession: false, deleteBranch: false))

        #expect(report.blocker == .locked("in use"))
        #expect(repo.exists(path))
    }

    @Test func noWorktreeMeansNoReport() async throws {
        // Never ran in a worktree.
        #expect(
            await cleaner.inspect(
                feature: feature(), project: project,
                runs: [Run(featureId: 7, sessionId: "s", workingDirectory: repo.path)], hasSession: false) == nil)
        // Ran in one that is gone already.
        #expect(
            await cleaner.inspect(feature: feature(), project: project, runs: runs("feat-7-gone"), hasSession: false)
                == nil)
    }

    @Test func aFolderGitDoesNotListIsLeftAlone() async throws {
        let path = WorktreeCleaner.path(repo: repo.path, name: "feat-7-thing")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)

        let report = try #require(
            await cleaner.cleanUp(
                feature: feature(), project: project, runs: runs("feat-7-thing"), hasSession: false, deleteBranch: true))

        #expect(report.blocker == .notAWorktree)
        #expect(repo.exists(path))
    }

    @Test func aWorktreeWhoseFolderIsGoneIsPruned() async throws {
        let path = try repo.addWorktree("feat-7-thing")
        try FileManager.default.removeItem(atPath: path)

        let report = try #require(
            await cleaner.cleanUp(
                feature: feature(), project: project, runs: runs("feat-7-thing"), hasSession: false, deleteBranch: false))

        #expect(report.removed)
        #expect(report.candidate.isPrunable)
        #expect(try !repo.git("worktree", "list").contains("feat-7-thing"))
    }

    @Test func deletesTheBranchWhenItIsMerged() async throws {
        let path = try repo.addWorktree("feat-7-thing")
        try repo.commit(in: path)
        try repo.git("merge", "-q", "--no-ff", "-m", "merge", "worktree-feat-7-thing")

        let report = try #require(
            await cleaner.cleanUp(
                feature: feature(), project: project, runs: runs("feat-7-thing"), hasSession: false, deleteBranch: true))

        #expect(report.removed)
        #expect(report.branch == .deleted("worktree-feat-7-thing"))
        #expect(try !repo.branches().contains("worktree-feat-7-thing"))
    }

    @Test func keepsAnUnmergedBranch() async throws {
        let path = try repo.addWorktree("feat-7-thing")
        try repo.commit(in: path)

        let report = try #require(
            await cleaner.cleanUp(
                feature: feature(), project: project, runs: runs("feat-7-thing"), hasSession: false, deleteBranch: true))

        #expect(report.removed)
        #expect(report.branch == .kept("worktree-feat-7-thing", reason: "it isn't merged."))
        #expect(try repo.branches().contains("worktree-feat-7-thing"))
    }

    @Test func gitStillRefusesABranchItCannotSeeMerged() async throws {
        // The PR merged (say, squashed) but nothing local says so: `git branch -d` keeps it.
        let path = try repo.addWorktree("feat-7-thing")
        try repo.commit(in: path)

        let report = try #require(
            await cleaner.cleanUp(
                feature: feature(prState: .merged), project: project, runs: runs("feat-7-thing"), hasSession: false,
                deleteBranch: true))

        #expect(report.removed)
        guard case .kept(let branch, let reason) = report.branch else {
            Issue.record("expected the branch to be kept, got \(report.branch)")
            return
        }
        #expect(branch == "worktree-feat-7-thing")
        #expect(reason.contains("not fully merged"))
        #expect(try repo.branches().contains("worktree-feat-7-thing"))
    }
}

/// The coordinator's cleanup: fresh liveness checks, notes, the project plan and cleanup on merge.
@MainActor
@Suite struct WorktreeCleanupCoordinatorTests {
    let temp: TempStore
    let repo: TempRepo
    let launcher = FakeLauncher()
    let prs = FakePRChecker()
    let coordinator: ExecutionCoordinator

    init() throws {
        temp = try TempStore()
        repo = try TempRepo()
        coordinator = ExecutionCoordinator(store: temp.store, launcher: launcher, prChecker: prs)
        coordinator.trustCheck = { _ in true }
    }

    var store: FeatureStore { temp.store }

    func project(cleanUpOnMerge: Bool = false, deleteMergedBranch: Bool = false) throws -> Project {
        try store.addProject(
            Project(
                name: "Repo", repoPath: repo.path, cleanUpOnMerge: cleanUpOnMerge, deleteMergedBranch: deleteMergedBranch))
    }

    /// A feature with status `status` that ran once in a real worktree (a run without a terminal). Returns it and
    /// the worktree's path.
    func featureWithWorktree(
        _ project: Project, title: String = "Thing", status: FeatureStatus = .done
    ) throws -> (Feature, String) {
        let feature = try store.createFeature(projectId: project.id!, title: title, status: .ready)
        let path = try repo.addWorktree(feature.worktreeName)
        try store.addRun(
            Run(featureId: feature.id!, sessionId: UUID().uuidString, worktreeName: feature.worktreeName,
                workingDirectory: repo.path))
        let updated = try store.updateFeature(id: feature.id!, FeatureChange(status: status), author: "user", enforceContract: false)
        return (updated, path)
    }

    /// Executes the feature (its tab opens in the fake launcher, so its session is live), then closes it as `status`.
    func liveFeature(_ project: Project, status: FeatureStatus = .done) async throws -> (Feature, String) {
        let feature = try store.createFeature(projectId: project.id!, title: "Live one", status: .ready)
        let path = try repo.addWorktree(feature.worktreeName)
        try await coordinator.execute(featureId: feature.id!)
        try store.updateFeature(id: feature.id!, FeatureChange(status: status), author: "user", enforceContract: false)
        return (feature, path)
    }

    @Test func cleanUpRemovesTheWorktreeAndNotesIt() async throws {
        let p = try project()
        let (f, path) = try featureWithWorktree(p)

        let report = try await coordinator.cleanUpWorktree(featureId: f.id!)

        #expect(report.removed)
        #expect(!repo.exists(path))
        let note = try #require(try store.notes(featureId: f.id!).last)
        #expect(note.author == "foreman")
        #expect(note.body == "Removed worktree \(f.worktreeName).")
        // Nothing left to clean up.
        await #expect(throws: CoordinatorError.noWorktree(featureId: f.id!)) {
            try await coordinator.cleanUpWorktree(featureId: f.id!)
        }
    }

    @Test func aLiveSessionsWorktreeIsNeverRemoved() async throws {
        let p = try project()
        let (f, path) = try await liveFeature(p, status: .dropped)
        #expect(coordinator.isLive(featureId: f.id!))

        let report = try await coordinator.cleanUpWorktree(featureId: f.id!)

        #expect(report.blocker == .liveSession)
        #expect(repo.exists(path))
        #expect(try store.notes(featureId: f.id!).last?.body.contains("its session is still open") == true)
    }

    @Test func aSessionOpenedByAnotherAppInstanceStillCounts() async throws {
        // A coordinator that never saw the terminal open (e.g. the app restarted) asks Ghostty afresh.
        let p = try project()
        let (f, path) = try await liveFeature(p)
        let restarted = ExecutionCoordinator(store: store, launcher: launcher, prChecker: prs)
        #expect(!restarted.livenessKnown)

        let report = try await restarted.cleanUpWorktree(featureId: f.id!)

        #expect(report.blocker == .liveSession)
        #expect(repo.exists(path))
    }

    @Test func aClosedTerminalNoLongerBlocks() async throws {
        let p = try project()
        let (f, path) = try await liveFeature(p)
        let terminal = try #require(try store.runs(featureId: f.id!).last?.ghosttyTerminalId)
        await launcher.close(terminal)
        await coordinator.refreshLiveness()

        let report = try await coordinator.cleanUpWorktree(featureId: f.id!)

        #expect(report.removed)
        #expect(!repo.exists(path))
    }

    @Test func ghosttyFailingKeepsEveryWorktree() async throws {
        let p = try project()
        let (f, path) = try featureWithWorktree(p)
        let failing = ExecutionCoordinator(store: store, launcher: FailingLiveness(), prChecker: prs)

        let report = try await failing.cleanUpWorktree(featureId: f.id!)

        guard case .livenessUnknown = report.blocker else {
            Issue.record("expected livenessUnknown, got \(String(describing: report.blocker))")
            return
        }
        #expect(repo.exists(path))
    }

    @Test func planListsClosedFeaturesWithReasonsAndRemovesOnlyTheClean() async throws {
        let p = try project()
        let (clean, cleanPath) = try featureWithWorktree(p, title: "Clean")
        let (dirty, dirtyPath) = try featureWithWorktree(p, title: "Dirty", status: .dropped)
        try repo.write("wip.txt", "wip\n", in: dirtyPath)
        let (open, openPath) = try featureWithWorktree(p, title: "Open", status: .review)
        let (live, livePath) = try await liveFeature(p)

        let plan = try await coordinator.planWorktreeCleanup(projectId: p.id!)

        #expect(plan.projectName == "Repo")
        #expect(plan.toRemove.map(\.featureId) == [clean.id!])
        #expect(Set(plan.kept.map(\.featureId)) == [dirty.id!, live.id!])
        #expect(plan.kept.first { $0.featureId == dirty.id! }?.blocker == .dirty(["?? wip.txt"]))
        #expect(plan.kept.first { $0.featureId == live.id! }?.blocker == .liveSession)
        #expect(!plan.candidates.contains { $0.featureId == open.id! })

        // The dirty one is cleaned meanwhile, but only what the plan listed as removable is touched.
        try FileManager.default.removeItem(atPath: (dirtyPath as NSString).appendingPathComponent("wip.txt"))
        let reports = await coordinator.cleanUpWorktrees(plan)

        #expect(reports.map(\.id) == [clean.id!])
        #expect(reports.allSatisfy { $0.removed })
        #expect(!repo.exists(cleanPath))
        #expect(repo.exists(dirtyPath))
        #expect(repo.exists(openPath))
        #expect(repo.exists(livePath))
    }

    @Test func cleanUpWorktreesChecksEachAgain() async throws {
        let p = try project()
        let (f, path) = try featureWithWorktree(p)
        let plan = try await coordinator.planWorktreeCleanup(projectId: p.id!)
        #expect(plan.toRemove.map(\.featureId) == [f.id!])
        try repo.write("late.txt", "late\n", in: path)

        let reports = await coordinator.cleanUpWorktrees(plan)

        #expect(reports.first?.blocker == .dirty(["?? late.txt"]))
        #expect(repo.exists(path))
    }

    @Test func mergeCleansUpWhenTheProjectSaysSo() async throws {
        let p = try project(cleanUpOnMerge: true, deleteMergedBranch: true)
        let (f, path) = try featureWithWorktree(p, status: .review)
        try repo.git("merge", "-q", "--no-ff", "-m", "merge", "worktree-\(f.worktreeName)")
        let url = "https://github.com/o/r/pull/1"
        try store.updateFeature(id: f.id!, FeatureChange(prUrl: url), author: "user")
        await prs.set(url, .merged)

        await coordinator.refreshPRStates()

        #expect(try store.feature(id: f.id!)?.status == .done)
        #expect(!repo.exists(path))
        #expect(try !repo.branches().contains("worktree-\(f.worktreeName)"))
        #expect(
            try store.notes(featureId: f.id!).last?.body
                == "Removed worktree \(f.worktreeName). Deleted its merged branch worktree-\(f.worktreeName).")
    }

    @Test func mergeLeavesWorktreesAloneByDefault() async throws {
        let p = try project()
        let (f, path) = try featureWithWorktree(p, status: .review)
        let url = "https://github.com/o/r/pull/1"
        try store.updateFeature(id: f.id!, FeatureChange(prUrl: url), author: "user")
        await prs.set(url, .merged)

        await coordinator.refreshPRStates()

        #expect(try store.feature(id: f.id!)?.status == .done)
        #expect(repo.exists(path))
    }

    @Test func mergeWaitsForAnOpenSessionThenCleansUp() async throws {
        let p = try project(cleanUpOnMerge: true)
        let (f, path) = try await liveFeature(p, status: .review)
        let url = "https://github.com/o/r/pull/2"
        try store.updateFeature(id: f.id!, FeatureChange(prUrl: url), author: "user")
        await prs.set(url, .merged)

        await coordinator.refreshPRStates()

        #expect(try store.feature(id: f.id!)?.status == .done)
        #expect(repo.exists(path))
        #expect(coordinator.pendingCleanups == [f.id!])
        #expect(try store.notes(featureId: f.id!).last?.body.contains("kept while its session is open") == true)

        await coordinator.refreshLiveness()
        #expect(repo.exists(path))  // Still open.

        let terminal = try #require(try store.runs(featureId: f.id!).last?.ghosttyTerminalId)
        await launcher.close(terminal)
        await coordinator.refreshLiveness()

        #expect(!repo.exists(path))
        #expect(coordinator.pendingCleanups.isEmpty)
        #expect(try store.notes(featureId: f.id!).last?.body == "Removed worktree \(f.worktreeName).")
    }

    /// A tmux session idle at its prompt is closed, so the worktree goes in the next poll.
    @Test func mergeClosesAnIdleTmuxSessionThenCleansUp() async throws {
        await launcher.useTmuxIds()
        let transcripts = FakeTranscripts(in: temp.dir)
        coordinator.usageReader = transcripts.reader
        let p = try project(cleanUpOnMerge: true)
        let (f, path) = try await liveFeature(p, status: .review)
        let run = try #require(try store.runs(featureId: f.id!).last)
        try transcripts.write(sessionId: run.sessionId, idle: true)
        let url = "https://github.com/o/r/pull/4"
        try store.updateFeature(id: f.id!, FeatureChange(prUrl: url), author: "user")
        await prs.set(url, .merged)

        await coordinator.refreshPRStates()
        #expect(coordinator.pendingCleanups == [f.id!])
        #expect(repo.exists(path))

        await coordinator.refreshLiveness()

        #expect(await launcher.closedIds == [run.ghosttyTerminalId!])
        #expect(!repo.exists(path))
        #expect(coordinator.pendingCleanups.isEmpty)
        #expect(try store.notes(featureId: f.id!).suffix(2).map(\.body) == [
            "Closed its session: the feature is done and claude was idle at its prompt.",
            "Removed worktree \(f.worktreeName).",
        ])
    }

    @Test func aPendingCleanupIsDroppedIfTheFeatureIsReopened() async throws {
        let p = try project(cleanUpOnMerge: true)
        let (f, path) = try await liveFeature(p, status: .review)
        let url = "https://github.com/o/r/pull/3"
        try store.updateFeature(id: f.id!, FeatureChange(prUrl: url), author: "user")
        await prs.set(url, .merged)
        await coordinator.refreshPRStates()
        #expect(coordinator.pendingCleanups == [f.id!])

        try store.updateFeature(id: f.id!, FeatureChange(status: .inProgress), author: "user")
        let terminal = try #require(try store.runs(featureId: f.id!).last?.ghosttyTerminalId)
        await launcher.close(terminal)
        await coordinator.refreshLiveness()

        #expect(coordinator.pendingCleanups.isEmpty)
        #expect(repo.exists(path))
    }
}

/// A launcher whose liveness query always fails (Ghostty scripting broken).
private struct FailingLiveness: TerminalLauncher {
    func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal] { [] }
    func focus(terminalId: String) async throws {}
    func liveTerminalIds() async throws -> Set<String> { throw LaunchError.notAuthorized }
}
