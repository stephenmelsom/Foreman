import Foundation
import GRDB
import Testing
@testable import ForemanStore

@Suite struct SubagentStoreTests {
    @Test func policyStorageForm() throws {
        #expect(SubagentPolicy.allowed.storageValue == "allowed")
        #expect(SubagentPolicy.off.storageValue == "off")
        #expect(SubagentPolicy.only(["Explore", "Plan"]).storageValue == "only:Explore,Plan")
        #expect(SubagentPolicy.only([]).storageValue == "only:")

        #expect(try SubagentPolicy.parse(" OFF ") == .off)
        #expect(try SubagentPolicy.parse("allowed") == .allowed)
        #expect(try SubagentPolicy.parse("only: Explore , Plan,,explore ") == .only(["Explore", "Plan"]))
        #expect(try SubagentPolicy.parse("only") == .only([]))
        #expect(try SubagentPolicy.parse("") == nil)
        #expect(try SubagentPolicy.parse(nil) == nil)
        #expect(throws: SubagentPolicy.InvalidPolicy(value: "sometimes")) { try SubagentPolicy.parse("sometimes") }
        #expect(throws: SubagentPolicy.InvalidPolicy(value: "off:Plan")) { try SubagentPolicy.parse("off:Plan") }

        // Types only exist for `.only`; commas and parentheses can't be part of one.
        #expect(SubagentPolicy(mode: .off, types: ["Plan"]).types.isEmpty)
        #expect(SubagentPolicy.only(["Agent(x)", " "]).types == ["Agentx"])
        #expect(SubagentPolicy.only([]).deniesAll)
        #expect(SubagentPolicy.off.deniesAll)
        #expect(!SubagentPolicy.only(["Plan"]).deniesAll)
        #expect(!SubagentPolicy.allowed.deniesAll)
        #expect(SubagentPolicy.only(["Explore", "Plan"]).summary == "Only Explore, Plan")

        // JSON is the storage string.
        let data = try JSONEncoder().encode(SessionSettings(subagents: .only(["Plan"])))
        #expect(String(decoding: data, as: UTF8.self).contains("\"subagents\":\"only:Plan\""))
        #expect(try JSONDecoder().decode(SessionSettings.self, from: data).subagents == .only(["Plan"]))
    }

    @Test func layeringIsFeatureBatchProjectGlobal() {
        let feature = SessionSettings(subagents: .only(["Plan"]))
        let batch = SessionSettings(subagents: .allowed)
        let project = SessionSettings(subagents: .off)
        let global = SessionSettings(subagents: .only(["Explore"]))
        #expect(SessionSettings.resolve(feature: feature, batch: batch, project: project, global: global).subagents
            == .only(["Plan"]))
        #expect(SessionSettings.resolve(feature: .none, batch: batch, project: project, global: global).subagents
            == .allowed)
        #expect(SessionSettings.resolve(feature: .none, project: project, global: global).subagents == .off)
        #expect(SessionSettings.resolve(feature: .none, project: .none, global: global).subagents == .only(["Explore"]))
        #expect(SessionSettings.resolve(feature: .none, project: .none).subagents == nil)
        #expect(!SessionSettings(subagents: .allowed).isEmpty)
    }

    @Test func settingsRoundTripThroughTheDatabase() throws {
        let temp = try TempStore()
        let store = temp.store
        let agents = #"{"reviewer": {"description": "Reviews", "prompt": "You review."}}"#
        var project = try store.addProject(
            Project(name: "P", repoPath: temp.dir.path + "/p", subagents: .off, customAgents: agents))
        #expect(try store.project(id: project.id!)?.subagents == .off)
        #expect(try store.project(id: project.id!)?.customAgents == agents)
        project.subagents = .only(["Explore", "reviewer"])
        project.mainAgent = "  "
        try store.updateProject(project)
        let saved = try #require(try store.project(id: project.id!))
        #expect(saved.subagents == .only(["Explore", "reviewer"]))
        #expect(saved.mainAgent == nil)
        project.mainAgent = " reviewer "
        try store.updateProject(project)
        #expect(try store.project(id: project.id!)?.mainAgent == "reviewer")

        let feature = try store.createFeature(projectId: project.id!, title: "F", subagents: .allowed)
        #expect(try store.feature(id: feature.id!)?.subagents == .allowed)
        try store.updateFeature(id: feature.id!, FeatureChange(title: "F2"), author: "user")
        #expect(try store.feature(id: feature.id!)?.subagents == .allowed)
        try store.updateFeature(id: feature.id!, FeatureChange(subagents: .only([])), author: "user")
        #expect(try store.feature(id: feature.id!)?.subagents == .only([]))
        try store.updateFeature(id: feature.id!, FeatureChange(clearSubagents: true), author: "user")
        #expect(try store.feature(id: feature.id!)?.subagents == nil)

        try store.addRun(Run(featureId: feature.id!, sessionId: "s", workingDirectory: "/p", subagents: .off))
        #expect(try store.runs(featureId: feature.id!).first?.sessionSettings == SessionSettings(subagents: .off))
        // Stored as the plain storage string, not JSON.
        let raw = try store.dbPool.read { db in try String.fetchOne(db, sql: "SELECT subagents FROM runs") }
        #expect(raw == "off")
    }

    @Test func invalidCustomAgentsAreNotSaved() throws {
        let temp = try TempStore()
        let store = temp.store
        var project = try store.addProject(Project(name: "P", repoPath: temp.dir.path + "/p"))
        project.customAgents = #"{"reviewer": {"description": "x"}"#
        #expect(throws: CustomAgents.Invalid.self) { try store.updateProject(project) }
        #expect(try store.project(id: project.id!)?.customAgents == "")
    }

    @Test func customAgentValidation() throws {
        #expect(try CustomAgents.validate("") == [])
        #expect(try CustomAgents.validate("  \n ") == [])
        let valid = #"{"b": {"description": "B", "prompt": "p", "tools": ["Read"]}, "a": {"description": "A", "prompt": "p"}}"#
        #expect(try CustomAgents.validate(valid) == ["a", "b"])
        #expect(CustomAgents.names(valid) == ["a", "b"])
        #expect(CustomAgents.names("nope") == [])

        func message(_ json: String) -> String? {
            do {
                try CustomAgents.validate(json)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        // Foundation accepts a trailing comma. Harmless: the command line passes the re-serialized JSON (`compact`).
        let trailing = #"{"reviewer": {"description": "R", "prompt": "p"},}"#
        #expect(message(trailing) == nil)
        #expect(CustomAgents.compact(trailing) == #"{"reviewer":{"description":"R","prompt":"p"}}"#)
        // Parse errors say where.
        let parse = try #require(message(#"{"a": {"description": "A",, "prompt": "p"}}"#))
        #expect(parse.hasPrefix("Not valid JSON: "))
        #expect(parse.count > "Not valid JSON: ".count)
        #expect(message("[1, 2]")?.contains("JSON object") == true)
        #expect(message(#"{"a": "just text"}"#) == #"Agent "a" must be an object with "description" and "prompt"."#)
        #expect(message(#"{"a": {"description": "A"}}"#) == #"Agent "a" needs a "prompt" string."#)
        #expect(message(#"{"a": {"description": " ", "prompt": "p"}}"#) == #"Agent "a" needs a "description" string."#)
        #expect(message(#"{"-a": {"description": "A", "prompt": "p"}}"#)?.contains("can't start with") == true)
        #expect(message(#"{"a(b)": {"description": "A", "prompt": "p"}}"#)?.contains("parentheses") == true)
    }

    @Test func customAgentsCompactToOneSafeLine() throws {
        let json = """
            {
              "rev": {
                "description": "It's \\"quoted\\"\\nand multi-line",
                "prompt": "Zero\u{200B}width / slash"
              }
            }
            """
        let compact = try #require(CustomAgents.compact(json))
        #expect(!compact.contains("\n"))
        #expect(!compact.unicodeScalars.contains { $0.properties.generalCategory == .format })
        #expect(compact.contains("\\u200b"))
        #expect(compact.contains("/ slash"))
        // The same object.
        let original = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary
        let round = try JSONSerialization.jsonObject(with: Data(compact.utf8)) as? NSDictionary
        #expect(original == round)
        #expect(CustomAgents.compact("") == nil)
        #expect(CustomAgents.compact("{bad") == nil)
    }

    /// A database from before subagents gains the columns, all unset.
    @Test func v7MigrationAddsColumns() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("foreman.db").path
        do {
            let queue = try DatabaseQueue(path: path)
            try FeatureStore.migrator.migrate(queue, upTo: "v6-pr-checks-review")
            try queue.write { db in
                try db.execute(
                    sql: "INSERT INTO projects (name, repo_path, created_at) VALUES ('p', '/p', ?)", arguments: [Date()])
                try db.execute(
                    sql: "INSERT INTO features (project_id, title, created_at, updated_at) VALUES (1, 'f', ?, ?)",
                    arguments: [Date(), Date()])
                try db.execute(
                    sql: "INSERT INTO runs (feature_id, session_id, working_directory, started_at) VALUES (1, 's', '/r', ?)",
                    arguments: [Date()])
            }
        }
        let store = try FeatureStore(path: path)
        let project = try #require(try store.project(id: 1))
        #expect(project.subagents == nil && project.customAgents == "" && project.mainAgent == nil)
        #expect(try store.feature(id: 1)?.subagents == nil)
        #expect(try store.runs(featureId: 1).first?.subagents == nil)
    }

    /// A database from before conflict tracking: projects resolve conflicts, features' conflict state is unknown.
    @Test func v9MigrationAddsConflictColumns() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("foreman.db").path
        do {
            let queue = try DatabaseQueue(path: path)
            try FeatureStore.migrator.migrate(queue, upTo: "v8-run-usage")
            try queue.write { db in
                try db.execute(
                    sql: "INSERT INTO projects (name, repo_path, created_at) VALUES ('p', '/p', ?)", arguments: [Date()])
                try db.execute(
                    sql: "INSERT INTO features (project_id, title, pr_checks, created_at, updated_at) VALUES (1, 'f', 'passing', ?, ?)",
                    arguments: [Date(), Date()])
            }
        }
        let store = try FeatureStore(path: path)
        #expect(try store.project(id: 1)?.resolveConflicts == true)
        let feature = try #require(try store.feature(id: 1))
        #expect(feature.prConflicting == nil)
        #expect(feature.prSignals == PRSignals(checks: .passing))
    }
}
