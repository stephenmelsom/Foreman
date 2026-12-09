import ForemanLaunch
import ForemanStore
import Foundation
import Testing
@testable import Foreman

/// Clean Up Worktree and Clean Up Closed Worktrees from the app, through the real `ExecutionCoordinator` against a temp
/// git repository with real worktrees (`FakeLauncher` stands in for Ghostty).
@MainActor
@Suite struct WorktreeCleanupAppTests {
    /// Waits (up to ~5 s) for an async coordinator action started by the model to land.
    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    /// `git <arguments>` in `directory`, ignoring the user's global and system config.
    @discardableResult
    private func git(_ arguments: String..., in directory: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        for key in ["GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME"] { environment[key] = "Foreman Tests" }
        for key in ["GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"] { environment[key] = "tests@example.invalid" }
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " ")) failed")
        return String(decoding: data, as: UTF8.self)
    }

    /// A model asking the real coordinator, and a project on a fresh git repo inside its temp dir.
    private func makeModel() throws -> (TempModel, FakeLauncher, Project) {
        let launcher = FakeLauncher()
        let temp = try TempModel(launcher: launcher)
        temp.model.simulatedLiveIds = nil
        let repo = temp.dir.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main", in: repo.path)
        try "hello\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try git("add", "README.md", in: repo.path)
        try git("commit", "-q", "-m", "initial", in: repo.path)
        let project = try temp.model.addProject(at: repo)
        return (temp, launcher, project)
    }

    /// A feature with `status` whose run used a real worktree. Returns its id and the worktree's path.
    private func closedFeature(
        _ temp: TempModel, _ project: Project, title: String, status: FeatureStatus = .done
    ) throws -> (Int64, String) {
        let feature = try temp.store.createFeature(projectId: project.id!, title: title, status: .ready)
        let path = WorktreeCleaner.path(repo: project.repoPath, name: feature.worktreeName)
        try git("worktree", "add", "-q", path, "-b", "worktree-\(feature.worktreeName)", in: project.repoPath)
        try temp.store.addRun(
            Run(featureId: feature.key, sessionId: UUID().uuidString, worktreeName: feature.worktreeName,
                workingDirectory: project.repoPath))
        try temp.store.updateFeature(id: feature.key, FeatureChange(status: status), author: "user", enforceContract: false)
        temp.model.reload()
        return (feature.key, path)
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    @Test func refusalCoversOpenFeaturesAndLiveSessions() throws {
        let temp = try TempModel()
        let model = temp.model
        let p = try temp.addProject("a")
        let open = try temp.store.createFeature(projectId: p, title: "open", status: .review).key
        let done = try temp.store.createFeature(projectId: p, title: "done", status: .done).key
        model.reload()

        #expect(model.worktreeCleanupRefusal(open) == "Only done or dropped features' worktrees are cleaned up.")
        #expect(model.worktreeCleanupRefusal(done) == nil)
        model.simulatedLiveIds = [done]
        #expect(model.worktreeCleanupRefusal(done)?.contains("session is still open") == true)

        model.cleanUpWorktree(featureId: open)
        #expect(model.errorMessage == "Only done or dropped features' worktrees are cleaned up.")
    }

    @Test func cleanUpWorktreeRemovesACleanOne() async throws {
        let (temp, _, project) = try makeModel()
        let model = temp.model
        let (id, path) = try closedFeature(temp, project, title: "Clean")
        let detail = try #require(try temp.store.detail(featureId: id))
        #expect(model.worktreePath(detail) == path)
        #expect(model.hasWorktree(id))

        model.cleanUpWorktree(featureId: id)

        try await eventually { !exists(path) }
        try await eventually { (try? temp.store.notes(featureId: id).last?.body)?.hasPrefix("Removed worktree") == true }
        #expect(model.errorMessage == nil)
        #expect(!model.hasWorktree(id))
    }

    @Test func cleanUpWorktreeShowsWhyADirtyOneIsKept() async throws {
        let (temp, _, project) = try makeModel()
        let model = temp.model
        let (id, path) = try closedFeature(temp, project, title: "Dirty", status: .dropped)
        try "wip\n".write(toFile: (path as NSString).appendingPathComponent("wip.txt"), atomically: true, encoding: .utf8)

        model.cleanUpWorktree(featureId: id)

        try await eventually { model.errorMessage != nil }
        #expect(model.errorMessage?.contains("uncommitted changes (?? wip.txt)") == true)
        #expect(exists(path))
    }

    @Test func cleanUpClosedWorktreesConfirmsThenRemovesOnlyTheRemovable() async throws {
        let (temp, launcher, project) = try makeModel()
        let model = temp.model
        let (clean, cleanPath) = try closedFeature(temp, project, title: "Clean")
        let (live, livePath) = try closedFeature(temp, project, title: "Live", status: .ready)
        model.requestExecute(featureIds: [live])
        try await eventually { launcher.openedSpecs.count == 1 }
        try await eventually { model.isLive(live) }
        try temp.store.updateFeature(id: live, FeatureChange(status: .done), author: "user", enforceContract: false)
        model.reload()

        model.requestWorktreeCleanup(projectId: project.id!)
        try await eventually { model.activeSheet != nil }
        guard case .cleanUpWorktrees(let plan) = model.activeSheet else {
            Issue.record("expected the cleanup sheet, got \(String(describing: model.activeSheet))")
            return
        }
        #expect(plan.toRemove.map(\.featureId) == [clean])
        #expect(plan.kept.map(\.featureId) == [live])
        #expect(plan.kept.first?.blocker == .liveSession)

        model.activeSheet = nil
        model.cleanUpWorktrees(plan)

        try await eventually { !exists(cleanPath) }
        #expect(exists(livePath))
    }
}
