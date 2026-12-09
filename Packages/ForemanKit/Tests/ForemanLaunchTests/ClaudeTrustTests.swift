import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

@Suite struct ClaudeTrustTests {
    func config(_ projects: [String: Bool]) throws -> (URL, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body = ["projects": projects.mapValues { ["hasTrustDialogAccepted": $0] }]
        let path = dir.appendingPathComponent(".claude.json").path
        try JSONSerialization.data(withJSONObject: body).write(to: URL(fileURLWithPath: path))
        return (dir, path)
    }

    @Test func trustedFolderAndChildrenOnly() throws {
        let (dir, path) = try config(["/code/a": true, "/code/b": false])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(ClaudeTrust.isTrusted("/code/a", configPath: path))
        #expect(ClaudeTrust.isTrusted("/code/a/sub/dir", configPath: path))
        #expect(!ClaudeTrust.isTrusted("/code/b", configPath: path))
        #expect(!ClaudeTrust.isTrusted("/code/c", configPath: path))
        #expect(!ClaudeTrust.isTrusted("/code", configPath: path))
    }

    @Test func unreadableConfigNeverBlocks() {
        #expect(ClaudeTrust.isTrusted("/x", configPath: "/nonexistent/.claude.json"))
    }

    @Test func configDirOverride() {
        #expect(ClaudeTrust.configPath(environment: ["CLAUDE_CONFIG_DIR": "/c"]) == "/c/.claude.json")
        #expect(ClaudeTrust.configPath(environment: [:]).hasSuffix("/.claude.json"))
    }

    @MainActor @Test func untrustedWorktreeProjectsAreRefusedAndSkipped() async throws {
        let temp = try TempStore()
        let launcher = FakeLauncher()
        let coordinator = ExecutionCoordinator(store: temp.store, launcher: launcher, prChecker: FakePRChecker())
        coordinator.trustCheck = { $0.hasSuffix("/trusted") }
        let untrusted = try temp.store.addProject(Project(name: "u", repoPath: temp.dir.path + "/untrusted"))
        let plain = try temp.store.addProject(
            Project(name: "p", repoPath: temp.dir.path + "/plain", useWorktree: false))
        let a = try temp.store.createFeature(projectId: untrusted.id!, title: "A", status: .ready)
        let b = try temp.store.createFeature(projectId: plain.id!, title: "B", status: .ready)

        await #expect(throws: CoordinatorError.untrustedWorkspace(path: untrusted.repoPath)) {
            try await coordinator.execute(featureId: a.id!)
        }
        #expect(try temp.store.runs(featureId: a.id!).isEmpty, "nothing recorded for a refused Execute")
        #expect(try temp.store.feature(id: a.id!)?.status == .ready)

        let plan = try coordinator.plan(featureIds: [a.id!, b.id!])
        #expect(plan.toStart.map(\.id) == [b.id], "without --worktree the trust dialog shows in the tab instead")
        #expect(plan.skipped.map(\.reason) == [.untrustedWorkspace])
        #expect(plan.warnings.contains { $0.contains(untrusted.repoPath) })

        try await coordinator.openTrustTab(projectId: untrusted.id!)
        let spec = try #require(await launcher.openCalls.last?.specs.first)
        #expect(spec.commandLine == "claude")
        #expect(spec.workingDirectory == untrusted.repoPath)
    }
}
