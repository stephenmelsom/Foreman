import Foundation
import GRDB
import Testing
@testable import ForemanStore

@Suite struct ModelStoreTests {
    @Test func modelsRoundTripAndBlankMeansNone() throws {
        let temp = try TempStore()
        let store = temp.store
        var project = try store.addProject(Project(name: "P", repoPath: temp.dir.path + "/p", model: "  "))
        #expect(project.model == nil)
        project.model = " opus "
        try store.updateProject(project)
        #expect(try store.project(id: project.id!)?.model == "opus")

        let feature = try store.createFeature(projectId: project.id!, title: "F", model: " claude-sonnet-5-5 ")
        #expect(try store.feature(id: feature.id!)?.model == "claude-sonnet-5-5")
        #expect(try store.createFeature(projectId: project.id!, title: "G", model: "").model == nil)

        // A change without `model` leaves it alone; a blank one clears it.
        try store.updateFeature(id: feature.id!, FeatureChange(title: "F2"), author: "user")
        #expect(try store.feature(id: feature.id!)?.model == "claude-sonnet-5-5")
        try store.updateFeature(id: feature.id!, FeatureChange(model: "haiku"), author: "user")
        #expect(try store.feature(id: feature.id!)?.model == "haiku")
        try store.updateFeature(id: feature.id!, FeatureChange(model: " "), author: "user")
        #expect(try store.feature(id: feature.id!)?.model == nil)

        let run = try store.addRun(
            Run(featureId: feature.id!, sessionId: "s", workingDirectory: "/p", model: "opus", effort: .xhigh))
        #expect(try store.runs(featureId: feature.id!).map(\.sessionSettings) == [SessionSettings(model: "opus", effort: .xhigh)])
        #expect(run.model == "opus")
    }

    @Test func effortRoundTripsAndClears() throws {
        let temp = try TempStore()
        let store = temp.store
        var project = try store.addProject(Project(name: "P", repoPath: temp.dir.path + "/p", effort: .high))
        #expect(try store.project(id: project.id!)?.effort == .high)
        project.effort = nil
        try store.updateProject(project)
        #expect(try store.project(id: project.id!)?.effort == nil)

        let feature = try store.createFeature(projectId: project.id!, title: "F", effort: .max)
        #expect(try store.feature(id: feature.id!)?.effort == .max)
        try store.updateFeature(id: feature.id!, FeatureChange(title: "F2"), author: "user")
        #expect(try store.feature(id: feature.id!)?.effort == .max)
        try store.updateFeature(id: feature.id!, FeatureChange(effort: .low), author: "user")
        #expect(try store.feature(id: feature.id!)?.effort == .low)
        try store.updateFeature(id: feature.id!, FeatureChange(clearEffort: true), author: "user")
        #expect(try store.feature(id: feature.id!)?.effort == nil)
    }

    /// A database made before models existed gains the columns, and a literal `--model` / valid `--effort` in a
    /// project's extra args moves to the project's settings.
    @Test func v2MigrationAddsColumnsAndMovesExtraArgsSettings() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("foreman.db").path

        do {
            let queue = try DatabaseQueue(path: path)
            try FeatureStore.migrator.migrate(queue, upTo: "v1")
            try queue.write { db in
                let rows: [(String, String)] = [
                    ("plain", "--model opus --add-dir ../x"),
                    ("equals", "--verbose --model=claude-opus-5-5"),
                    ("quoted", "--model 'claude-opus-5-5[1m]'"),
                    ("variable", "--model $MODEL"),
                    ("none", "--add-dir ../y"),
                    ("both", "--effort high --model sonnet --verbose"),
                    ("badEffort", "--effort turbo"),
                ]
                for (name, extra) in rows {
                    try db.execute(
                        sql: "INSERT INTO projects (name, repo_path, extra_claude_args, created_at) VALUES (?, ?, ?, ?)",
                        arguments: [name, "/repos/\(name)", extra, Date()])
                }
                try db.execute(
                    sql: "INSERT INTO features (project_id, title, created_at, updated_at) VALUES (1, 'old', ?, ?)",
                    arguments: [Date(), Date()])
                try db.execute(
                    sql: "INSERT INTO runs (feature_id, session_id, working_directory, started_at) VALUES (1, 's', '/r', ?)",
                    arguments: [Date()])
            }
        }

        let store = try FeatureStore(path: path)
        let projects = Dictionary(uniqueKeysWithValues: try store.projects().map { ($0.name, $0) })
        #expect(projects["plain"]?.model == "opus")
        #expect(projects["plain"]?.extraClaudeArgs == "--add-dir ../x")
        #expect(projects["equals"]?.model == "claude-opus-5-5")
        #expect(projects["equals"]?.extraClaudeArgs == "--verbose")
        #expect(projects["quoted"]?.model == "claude-opus-5-5[1m]")
        #expect(projects["quoted"]?.extraClaudeArgs == "")
        // Not literal: left where it was.
        #expect(projects["variable"]?.model == nil)
        #expect(projects["variable"]?.extraClaudeArgs == "--model $MODEL")
        #expect(projects["none"]?.model == nil)
        #expect(projects["none"]?.extraClaudeArgs == "--add-dir ../y")
        #expect(projects["both"]?.sessionSettings == SessionSettings(model: "sonnet", effort: .high))
        #expect(projects["both"]?.extraClaudeArgs == "--verbose")
        #expect(projects["badEffort"]?.effort == nil)
        #expect(projects["badEffort"]?.extraClaudeArgs == "--effort turbo")
        #expect(projects["plain"]?.effort == nil)

        #expect(try store.feature(id: 1)?.sessionSettings == SessionSettings.none)
        #expect(try store.runs(featureId: 1).first?.sessionSettings == SessionSettings.none)
    }
}
