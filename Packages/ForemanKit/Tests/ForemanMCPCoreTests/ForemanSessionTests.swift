import Foundation
import Testing
@testable import ForemanMCPCore
import ForemanStore

/// A store on a fresh temp file, removed when the value goes away.
final class TempStore {
    let dir: URL
    let store: FeatureStore

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-mcp-tests-\(UUID().uuidString)")
        store = try FeatureStore(path: dir.appendingPathComponent("foreman.db").path)
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    /// A directory under the temp dir (created), standing in for a repo's main checkout.
    func makeDir(_ name: String) throws -> String {
        let url = dir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return FeatureStore.normalise(url.path)
    }

    /// A git fake: every directory under one of `repos` (main checkout → its linked worktrees) belongs to it.
    static func fakeGit(_ repos: [String: [String]]) -> GitRunner {
        { args, dir in
            for (main, worktrees) in repos {
                for root in [main] + worktrees where dir == root || dir.hasPrefix(root + "/") {
                    if args.contains("--git-common-dir") { return main + "/.git" }
                    if args.contains("--show-toplevel") { return root }
                }
            }
            return nil
        }
    }

    func session(
        env: [String: String] = [:], cwd: String? = nil, repos: [String: [String]] = [:]
    ) -> ForemanSession {
        ForemanSession(store: store, environment: env, cwd: cwd ?? dir.path, git: Self.fakeGit(repos))
    }
}

/// The error message `call` throws, or nil if it succeeded.
func errorMessage(_ body: () throws -> Any) -> String? {
    do {
        _ = try body()
        return nil
    } catch let error as ToolError {
        return error.message
    } catch {
        return "unexpected \(type(of: error)): \(error)"
    }
}

/// The JSON after the first line of a tool's "summary:\n{json}" output.
func jsonBody(_ text: String) throws -> [String: Any] {
    let start = try #require(text.firstIndex(where: { $0 == "{" }))
    let data = Data(text[start...].utf8)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// The rows of a `lines`-style JSON array in a tool's output.
func jsonRows(_ text: String) throws -> [[String: Any]] {
    let start = try #require(text.firstIndex(where: { $0 == "[" }))
    let data = Data(text[start...].utf8)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
}

@Suite struct ToolSpecTests {
    /// Merging is user-only: sessions open PRs, the human merges them in the app.
    @Test func noToolCanMerge() {
        for spec in ForemanSession.toolSpecs {
            #expect(!spec.name.lowercased().contains("merge"))
            #expect(!spec.argumentNames.contains { $0.lowercased().contains("merge") }, "\(spec.name)")
        }
    }

    @Test func specsCoverEveryToolWithObjectSchemas() throws {
        let names = ForemanSession.toolSpecs.map(\.name)
        #expect(names == [
            "list_projects", "list_features", "get_feature", "create_feature", "update_feature", "add_note",
            "add_project", "get_project", "update_project",
        ])
        for spec in ForemanSession.toolSpecs {
            guard case .object(let schema) = spec.schema else {
                Issue.record("\(spec.name) schema isn't an object")
                continue
            }
            #expect(schema["type"] == "object")
            #expect(!spec.description.isEmpty)
        }
        let create = try #require(ForemanSession.toolSpecs.first { $0.name == "create_feature" })
        guard case .object(let schema) = create.schema else { return }
        #expect(schema["required"] == ["title"])
        #expect(create.argumentNames == ["title", "body", "acceptance", "priority", "status", "project", "model", "effort", "blocked_by"])
    }

    @Test func schemaRoundTripsThroughJSON() throws {
        for spec in ForemanSession.toolSpecs {
            let data = try JSONEncoder().encode(spec.schema)
            #expect(try JSONDecoder().decode(JSONValue.self, from: data) == spec.schema)
        }
    }
}

@Suite struct IdentityTests {
    @Test func authorUsesFirstEightCharsOfSessionId() throws {
        let temp = try TempStore()
        #expect(temp.session(env: ["FOREMAN_SESSION_ID": "0f3c9a2e-1b7d-4c55-9e2a-123456789abc"]).author == "claude:0f3c9a2e")
        #expect(temp.session(env: ["FOREMAN_SESSION_ID": "abc"]).author == "claude:abc")
        #expect(temp.session(env: ["FOREMAN_SESSION_ID": ""]).author == "claude")
        #expect(temp.session().author == "claude")
    }

    @Test func notesAndStatusNotesCarryTheAuthor() throws {
        let temp = try TempStore()
        let p = try temp.store.addProject(Project(name: "P", repoPath: try temp.makeDir("p"), doneKind: .manual)).id!
        let f = try temp.store.createFeature(projectId: p, title: "T", status: .ready).id!
        let session = temp.session(env: ["FOREMAN_FEATURE_ID": "\(f)", "FOREMAN_SESSION_ID": "deadbeefcafe"])
        _ = try session.call(name: "add_note", arguments: ["body": "hi"])
        _ = try session.call(name: "update_feature", arguments: ["status": "in_progress"])
        let notes = try temp.store.notes(featureId: f)
        #expect(notes.map(\.author) == ["claude:deadbeef", "claude:deadbeef"])
        #expect(notes.map(\.kind) == [.note, .status])
    }
}

@Suite struct ToolTests {
    @Test func listProjectsShowsCounts() throws {
        let temp = try TempStore()
        let a = try temp.store.addProject(Project(name: "Alpha", repoPath: try temp.makeDir("a"))).id!
        _ = try temp.store.addProject(Project(name: "Beta", repoPath: try temp.makeDir("b"), doneKind: .commit))
        try temp.store.createFeature(projectId: a, title: "one")
        try temp.store.createFeature(projectId: a, title: "two", status: .ready)
        try temp.store.createFeature(projectId: a, title: "three", status: .ready)

        let rows = try jsonRows(try temp.session().call(name: "list_projects"))
        #expect(rows.map { $0["name"] as? String } == ["Alpha", "Beta"])
        #expect(rows[0]["features"] as? [String: Int] == ["idea": 1, "ready": 2])
        #expect(rows[1]["features"] as? [String: Int] == [:])
        #expect(rows[1]["done_kind"] as? String == "commit")
        #expect(rows[0]["repo_path"] as? String == (try temp.makeDir("a")))
    }

    @Test func listFeaturesScopesByProjectCwdAndStatus() throws {
        let temp = try TempStore()
        let aPath = try temp.makeDir("a")
        let a = try temp.store.addProject(Project(name: "Alpha", repoPath: aPath)).id!
        let b = try temp.store.addProject(Project(name: "Beta", repoPath: try temp.makeDir("b"))).id!
        let a1 = try temp.store.createFeature(projectId: a, title: "a idea").id!
        let a2 = try temp.store.createFeature(projectId: a, title: "a ready", status: .ready, priority: 2).id!
        let b1 = try temp.store.createFeature(projectId: b, title: "b running", status: .inProgress).id!

        // Outside any tracked repo: everything.
        let all = try temp.session().call(name: "list_features")
        #expect(all.hasPrefix("Features in all projects:"))
        #expect(try jsonRows(all).map { $0["id"] as? Int64 } == [b1, a2, a1])

        // From a worktree of Alpha: only Alpha.
        let wt = aPath + "-wt"
        let session = temp.session(cwd: wt + "/Sources", repos: [aPath: [wt]])
        let fromCwd = try session.call(name: "list_features")
        #expect(fromCwd.hasPrefix("Features in project Alpha:"))
        #expect(try jsonRows(fromCwd).map { $0["id"] as? Int64 } == [a2, a1])

        // Explicit project by name (any case) or id, and status filters.
        let byName = try jsonRows(try session.call(name: "list_features", arguments: ["project": "beta"]))
        #expect(byName.map { $0["title"] as? String } == ["b running"])
        #expect(byName[0]["project"] as? String == "Beta")
        let byId = try jsonRows(try session.call(name: "list_features", arguments: ["project": .int(b)]))
        #expect(byId.count == 1)
        let ready = try jsonRows(try session.call(name: "list_features", arguments: ["status": "ready"]))
        #expect(ready.map { $0["id"] as? Int64 } == [a2])
        let several = try jsonRows(
            try temp.session().call(name: "list_features", arguments: ["status": ["idea", "in_progress"]]))
        #expect(several.map { $0["id"] as? Int64 } == [b1, a1])
        #expect(try session.call(name: "list_features", arguments: ["status": "done"]) == "No features in project Alpha.")
    }

    @Test func getFeatureReturnsEverything() throws {
        let temp = try TempStore()
        let p = try temp.store.addProject(Project(name: "Alpha", repoPath: try temp.makeDir("a"))).id!
        let f = try temp.store.createFeature(
            projectId: p, title: "Widget", body: "Make a widget.", acceptance: "- It spins.", status: .ready).id!
        try temp.store.addNote(featureId: f, author: "user", kind: .question, body: "Which colour?")
        try temp.store.addRun(Run(featureId: f, sessionId: "abc", workingDirectory: "/tmp"))

        let json = try jsonBody(try temp.session().call(name: "get_feature", arguments: ["id": .int(f)]))
        let feature = try #require(json["feature"] as? [String: Any])
        #expect(feature["title"] as? String == "Widget")
        #expect(feature["status"] as? String == "ready")
        #expect(feature["body"] as? String == "Make a widget.")
        let project = try #require(json["project"] as? [String: Any])
        #expect(project["name"] as? String == "Alpha")
        #expect(project["repo_path"] as? String == (try temp.makeDir("a")))
        #expect((json["notes"] as? [[String: Any]])?.first?["body"] as? String == "Which colour?")
        #expect((json["runs"] as? [[String: Any]])?.first?["session_id"] as? String == "abc")
        let contract = try #require(json["done_contract"] as? String)
        #expect(contract.hasPrefix("Definition of done (Pull request opened):"))
        #expect(contract.contains("Acceptance criteria for this feature:\n- It spins."))
    }

    @Test func getFeatureDefaultsToTheEnvironmentId() throws {
        let temp = try TempStore()
        let p = try temp.store.addProject(Project(name: "Alpha", repoPath: try temp.makeDir("a"))).id!
        _ = try temp.store.createFeature(projectId: p, title: "Other")
        let f = try temp.store.createFeature(projectId: p, title: "Mine").id!
        let session = temp.session(env: ["FOREMAN_FEATURE_ID": "\(f)"])
        let json = try jsonBody(try session.call(name: "get_feature"))
        #expect((json["feature"] as? [String: Any])?["title"] as? String == "Mine")
        // An explicit id wins over the environment.
        let other = try jsonBody(try session.call(name: "get_feature", arguments: ["id": .int(f - 1)]))
        #expect((other["feature"] as? [String: Any])?["title"] as? String == "Other")
        // A numeric string works as an id too.
        let str = try jsonBody(try session.call(name: "get_feature", arguments: ["id": .string("\(f)")]))
        #expect((str["feature"] as? [String: Any])?["title"] as? String == "Mine")
    }

    @Test func createFeatureDefaultsAndValidation() throws {
        let temp = try TempStore()
        let aPath = try temp.makeDir("a")
        let a = try temp.store.addProject(Project(name: "Alpha", repoPath: aPath)).id!
        let b = try temp.store.addProject(Project(name: "Beta", repoPath: try temp.makeDir("b"))).id!
        let session = temp.session(cwd: aPath, repos: [aPath: []])

        let out = try session.call(
            name: "create_feature",
            arguments: ["title": "  Faster startup ", "body": "Profile it.", "acceptance": "- < 1 s", "priority": 3])
        #expect(out.hasPrefix("Created feature #"))
        let created = try #require(try temp.store.features(projectId: a).first)
        #expect(created.title == "Faster startup")
        #expect(created.body == "Profile it.")
        #expect(created.acceptance == "- < 1 s")
        #expect(created.priority == 3)
        #expect(created.status == .idea)
        #expect(created.createdBy == "claude")

        _ = try session.call(name: "create_feature", arguments: ["title": "In beta", "project": "Beta", "status": "ready"])
        let inBeta = try #require(try temp.store.features(projectId: b).first)
        #expect(inBeta.status == .ready)

        #expect(errorMessage { try session.call(name: "create_feature", arguments: ["title": "x", "status": "in_progress"]) }
            == "create_feature only takes status idea or ready, not in_progress.")
        #expect(errorMessage { try session.call(name: "create_feature", arguments: ["title": "  "]) }
            == "`title` must not be empty.")
        #expect(errorMessage { try session.call(name: "create_feature") } == "`title` is required.")
        #expect(errorMessage { try session.call(name: "create_feature", arguments: ["title": "x", "project": "Gamma"]) }?
            .hasPrefix("No project named \"Gamma\". Projects: Alpha (id \(a)), Beta (id \(b)).") == true)
        // Not in a tracked repo and no project given.
        let elsewhere = temp.session(cwd: "/nowhere")
        #expect(errorMessage { try elsewhere.call(name: "create_feature", arguments: ["title": "x"]) }?
            .contains("isn't in a tracked project") == true)
    }

    @Test func updateFeatureEditsFieldsAndAppendsTheNote() throws {
        let temp = try TempStore()
        let p = try temp.store.addProject(Project(name: "Alpha", repoPath: try temp.makeDir("a"))).id!
        let f = try temp.store.createFeature(projectId: p, title: "Old", status: .ready).id!
        let session = temp.session(env: ["FOREMAN_FEATURE_ID": "\(f)", "FOREMAN_SESSION_ID": "12345678-aaaa"])

        let out = try session.call(
            name: "update_feature",
            arguments: ["status": "in_progress", "title": "New", "priority": 4, "note": "starting on it"])
        #expect(out.hasPrefix("Updated feature #\(f) (ready → in_progress):"))
        let feature = try #require(try temp.store.feature(id: f))
        #expect(feature.title == "New")
        #expect(feature.priority == 4)
        #expect(feature.status == .inProgress)
        let statusNote = try #require(try temp.store.notes(featureId: f).last)
        #expect(statusNote.kind == .status)
        #expect(statusNote.body == "Ready → In Progress: starting on it")
        #expect(statusNote.author == "claude:12345678")

        // A note without a status change is kept as a plain note.
        _ = try session.call(name: "update_feature", arguments: ["body": "Spec", "note": "rewrote the spec"])
        let plain = try #require(try temp.store.notes(featureId: f).last)
        #expect(plain.kind == .note)
        #expect(plain.body == "rewrote the spec")
        #expect(try temp.store.feature(id: f)?.body == "Spec")
    }

    @Test func updateFeatureEnforcesTheDoneContract() throws {
        let temp = try TempStore()
        let p = try temp.store.addProject(Project(name: "Alpha", repoPath: try temp.makeDir("a"))).id!
        let f = try temp.store.createFeature(projectId: p, title: "T", status: .inProgress).id!
        let session = temp.session(env: ["FOREMAN_FEATURE_ID": "\(f)"])

        let message = errorMessage { try session.call(name: "update_feature", arguments: ["status": "review"]) }
        #expect(message == DoneContractViolation.missingPullRequest(status: .review).errorDescription)
        #expect(message?.contains("record pr_url") == true)
        #expect(try temp.store.feature(id: f)?.status == .inProgress)
        // Only the branch isn't enough for a pr project either.
        #expect(errorMessage {
            try session.call(name: "update_feature", arguments: ["status": "review", "branch": "feat-1-t"])
        } == message)
        #expect(try temp.store.feature(id: f)?.branch == nil)

        // Branch + PR + status in one call passes.
        let out = try session.call(
            name: "update_feature",
            arguments: ["status": "review", "branch": "feat-1-t", "pr_url": "https://github.com/o/r/pull/7"])
        #expect(out.contains("(in_progress → review)"))
        let feature = try #require(try temp.store.feature(id: f))
        #expect(feature.status == .review)
        #expect(feature.branch == "feat-1-t")
        #expect(feature.prUrl == "https://github.com/o/r/pull/7")

        // A commit project needs a branch.
        let c = try temp.store.addProject(Project(name: "C", repoPath: try temp.makeDir("c"), doneKind: .commit)).id!
        let g = try temp.store.createFeature(projectId: c, title: "G", status: .inProgress).id!
        #expect(errorMessage { try session.call(name: "update_feature", arguments: ["id": .int(g), "status": "done"]) }
            == DoneContractViolation.missingBranch(status: .done).errorDescription)
        _ = try session.call(name: "update_feature", arguments: ["id": .int(g), "status": "done", "branch": "main"])
        #expect(try temp.store.feature(id: g)?.status == .done)
    }

    @Test func addNoteKindsAndDefaults() throws {
        let temp = try TempStore()
        let p = try temp.store.addProject(Project(name: "Alpha", repoPath: try temp.makeDir("a"))).id!
        let f = try temp.store.createFeature(projectId: p, title: "T").id!
        let g = try temp.store.createFeature(projectId: p, title: "U").id!
        let session = temp.session(env: ["FOREMAN_FEATURE_ID": "\(f)", "FOREMAN_SESSION_ID": "s1"])

        #expect(try session.call(name: "add_note", arguments: ["body": "plain"]).hasSuffix("to feature #\(f) as claude:s1."))
        _ = try session.call(name: "add_note", arguments: ["body": "halfway", "kind": "progress"])
        _ = try session.call(name: "add_note", arguments: ["body": "which API?", "kind": "question"])
        _ = try session.call(name: "add_note", arguments: ["id": .int(g), "body": "elsewhere"])
        #expect(try temp.store.notes(featureId: f).map(\.kind) == [.note, .progress, .question])
        #expect(try temp.store.notes(featureId: f).map(\.body) == ["plain", "halfway", "which API?"])
        #expect(try temp.store.notes(featureId: g).map(\.body) == ["elsewhere"])

        #expect(errorMessage { try session.call(name: "add_note", arguments: ["body": "x", "kind": "status"]) }
            == "`kind`: unknown note kind \"status\". Valid kinds: note, progress, question.")
        #expect(errorMessage { try session.call(name: "add_note", arguments: ["body": ""]) } == "`body` must not be empty.")
    }

    @Test func addProjectFromCwdAndExplicitPath() throws {
        let temp = try TempStore()
        let main = try temp.makeDir("Widgets")
        let wt = try temp.makeDir("Widgets/.claude/worktrees/feat")
        let session = temp.session(cwd: wt, repos: [main: [wt]])

        let out = try session.call(name: "add_project")
        #expect(out.hasPrefix("Added project \"Widgets\""))
        let project = try #require(try temp.store.project(repoPath: main))
        #expect(project.name == "Widgets")
        #expect(project.repoPath == main)
        #expect(errorMessage { try session.call(name: "add_project") }?.contains("already tracked as project \"Widgets\"") == true)

        let other = try temp.makeDir("other")
        _ = try session.call(name: "add_project", arguments: ["repo_path": .string(other), "name": "Gadgets"])
        #expect(try temp.store.project(repoPath: other)?.name == "Gadgets")

        #expect(errorMessage { try session.call(name: "add_project", arguments: ["repo_path": "/no/such/dir"]) }
            == "/no/such/dir isn't a directory.")
        #expect(errorMessage { try temp.session(cwd: "/tmp").call(name: "add_project") }?
            .contains("isn't in a git repository") == true)
    }
}

@Suite struct BadArgumentTests {
    @Test func clearErrors() throws {
        let temp = try TempStore()
        let p = try temp.store.addProject(Project(name: "Alpha", repoPath: try temp.makeDir("a"))).id!
        let f = try temp.store.createFeature(projectId: p, title: "T").id!
        let session = temp.session()

        #expect(errorMessage { try session.call(name: "get_feature") }?.hasPrefix("No feature id: pass `id`") == true)
        #expect(errorMessage { try session.call(name: "get_feature", arguments: ["id": 999]) } == "No feature with id 999.")
        #expect(errorMessage { try session.call(name: "update_feature", arguments: ["id": 999, "status": "ready"]) }
            == "No feature with id 999.")
        #expect(errorMessage { try session.call(name: "add_note", arguments: ["id": 999, "body": "x"]) }
            == "No feature with id 999.")
        #expect(errorMessage { try session.call(name: "get_feature", arguments: ["id": "abc"]) }
            == "`id` must be an integer, not a string.")
        #expect(errorMessage { try session.call(name: "update_feature", arguments: ["id": .int(f), "status": "finished"]) }
            == "`status`: unknown status \"finished\". Valid statuses: idea, ready, in_progress, review, done, dropped.")
        #expect(errorMessage { try session.call(name: "list_features", arguments: ["status": ["ready", 3]]) }
            == "`status` items must be strings, not a number.")
        #expect(errorMessage { try session.call(name: "list_features", arguments: ["project": 42]) }?
            .hasPrefix("No project with id 42.") == true)
        #expect(errorMessage { try session.call(name: "list_features", arguments: ["project": true]) }
            == "`project` must be a project id or name, not a boolean.")
        #expect(errorMessage { try session.call(name: "update_feature", arguments: ["id": .int(f)]) }?
            .hasPrefix("Nothing to update") == true)
        #expect(errorMessage { try session.call(name: "update_feature", arguments: ["id": .int(f), "title": " "]) }
            == "`title` must not be empty.")
        #expect(errorMessage { try session.call(name: "update_feature", arguments: ["id": .int(f), "priority": "high"]) }
            == "`priority` must be an integer, not a string.")
        #expect(errorMessage { try session.call(name: "update_feature", arguments: ["id": .int(f), "prurl": "x"]) }?
            .hasPrefix("update_feature doesn't take `prurl`.") == true)
        #expect(errorMessage { try session.call(name: "list_projects", arguments: ["x": 1]) }
            == "list_projects doesn't take `x`. It takes no arguments.")
        #expect(errorMessage { try session.call(name: "delete_everything") } == "Unknown tool \"delete_everything\".")
        #expect(errorMessage { try temp.session(env: ["FOREMAN_FEATURE_ID": "seven"]).call(name: "get_feature") }
            == "$FOREMAN_FEATURE_ID is \"seven\", not a feature id.")
        // Explicit nulls count as absent.
        #expect(errorMessage { try session.call(name: "get_feature", arguments: ["id": .null]) }?
            .hasPrefix("No feature id") == true)
        // The rejected update left the feature alone.
        #expect(try temp.store.feature(id: f)?.status == .idea)
    }
}

@Suite struct ContextTests {
    @Test func nothingWithoutAFeature() throws {
        let temp = try TempStore()
        #expect(try temp.session().contextMarkdown() == nil)
        #expect(try temp.session(env: ["FOREMAN_FEATURE_ID": ""]).contextMarkdown() == nil)
    }

    @Test func briefingHasTheFeatureContractAndLastFiveNotes() throws {
        let temp = try TempStore()
        let repo = try temp.makeDir("a")
        let p = try temp.store.addProject(Project(name: "Alpha", repoPath: repo)).id!
        let f = try temp.store.createFeature(
            projectId: p, title: "Widget", acceptance: "- It spins.", status: .inProgress, priority: 2).id!
        for i in 1...7 { try temp.store.addNote(featureId: f, author: "user", kind: .progress, body: "step \(i)") }

        let text = try #require(try temp.session(env: ["FOREMAN_FEATURE_ID": "\(f)"]).contextMarkdown())
        #expect(text.hasPrefix("# Foreman feature #\(f): Widget\n"))
        #expect(text.contains("- Status: in_progress"))
        #expect(text.contains("- Project: Alpha (\(repo))"))
        #expect(text.contains("- Priority: 2"))
        #expect(text.contains("## Definition of done (Pull request opened):"))
        #expect(text.contains("Acceptance criteria for this feature:\n- It spins."))
        #expect(text.contains("## Last 5 notes"))
        #expect(!text.contains("step 2"))
        for i in 3...7 { #expect(text.contains("progress by user: step \(i)")) }
    }

    @Test func unknownFeatureSaysSo() throws {
        let temp = try TempStore()
        let text = try #require(try temp.session(env: ["FOREMAN_FEATURE_ID": "41"]).contextMarkdown())
        #expect(text.contains("there is no such feature"))
    }

    @Test func hookJSONWrapsTheMarkdown() throws {
        let json = try ForemanSession.sessionStartHookJSON("# Title\n\"quoted\" line\n")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let output = try #require(object["hookSpecificOutput"] as? [String: String])
        #expect(output == ["hookEventName": "SessionStart", "additionalContext": "# Title\n\"quoted\" line\n"])
    }
}

@Suite struct GitInferenceTests {
    @Test func injectedGitMapsWorktreeToMainCheckout() {
        let git = TempStore.fakeGit(["/r/main": ["/r/wt"]])
        #expect(GitRepo.mainCheckout(of: "/r/wt/deep/dir", git: git) == "/r/main")
        #expect(GitRepo.mainCheckout(of: "/r/main", git: git) == "/r/main")
        #expect(GitRepo.mainCheckout(of: "/elsewhere", git: git) == nil)
        // A common dir that isn't a `.git` (bare repo, submodule) falls back to the toplevel.
        let bare: GitRunner = { args, _ in args.contains("--git-common-dir") ? "/r/modules/sub" : "/r/sub" }
        #expect(GitRepo.mainCheckout(of: "/r/sub", git: bare) == "/r/sub")
    }

    @Test func realGitWorktreeResolvesToTheMainRepo() throws {
        let temp = try TempStore()
        let root = try temp.makeDir("git")
        let repo = root + "/Main Repo"
        let worktree = root + "/wt"
        func git(_ args: String..., in dir: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", dir, "-c", "user.name=Test", "-c", "user.email=test@example.com"] + args
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0, "git \(args.joined(separator: " ")) failed")
        }
        try git("init", "-q", "Main Repo", in: root)
        try git("commit", "-q", "--allow-empty", "-m", "init", in: repo)
        try git("worktree", "add", "-q", "-b", "feat", worktree, in: repo)
        try FileManager.default.createDirectory(atPath: worktree + "/Sources", withIntermediateDirectories: true)

        #expect(GitRepo.mainCheckout(of: worktree + "/Sources", git: GitRepo.system).map(FeatureStore.normalise) == repo)
        #expect(GitRepo.mainCheckout(of: repo, git: GitRepo.system).map(FeatureStore.normalise) == repo)
        #expect(GitRepo.mainCheckout(of: temp.dir.path, git: GitRepo.system) == nil)

        // From the worktree, add_project records the main checkout and list_features finds it.
        let session = ForemanSession(store: temp.store, environment: [:], cwd: worktree + "/Sources")
        let out = try session.call(name: "add_project")
        #expect(out.hasPrefix("Added project \"Main Repo\""))
        let project = try #require(try session.currentProject())
        #expect(project.repoPath == repo)
        try temp.store.createFeature(projectId: project.id!, title: "Found it")
        #expect(try session.call(name: "list_features").hasPrefix("Features in project Main Repo:"))
    }
}

@Suite struct ProjectSettingsTests {
    @Test func getAndUpdateProjectFromCwd() throws {
        let temp = try TempStore()
        let repo = try temp.makeDir("whittle")
        let worktree = repo + "/.claude/worktrees/feat-1-x"
        let session = temp.session(cwd: worktree, repos: [repo: [worktree]])
        _ = try session.call(name: "add_project", arguments: [:])

        let before = try jsonBody(try session.call(name: "get_project"))
        #expect(before["repo_path"] as? String == repo)
        #expect(before["done_kind"] as? String == "pr")

        let out = try session.call(
            name: "update_project",
            arguments: [
                "done_checklist": "- scripts/ci-local.sh passes\n- PR open",
                "max_parallel": 3, "use_worktree": false, "extra_claude_args": " --model opus ",
            ])
        #expect(out.contains("done_checklist, max_parallel"))
        let project = try #require(try temp.store.project(repoPath: repo))
        #expect(project.doneChecklist == "- scripts/ci-local.sh passes\n- PR open")
        #expect(project.maxParallel == 3)
        #expect(!project.useWorktree)
        #expect(project.extraClaudeArgs == "--model opus")
        #expect(project.doneKind == .pr, "fields not passed stay as they were")

        // An empty checklist resets to the default; done_kind is validated.
        _ = try session.call(name: "update_project", arguments: ["done_checklist": "  ", "done_kind": "COMMIT"])
        let reset = try #require(try temp.store.project(repoPath: repo))
        #expect(reset.doneChecklist == Project.defaultDoneChecklist)
        #expect(reset.doneKind == .commit)
    }

    @Test func updateProjectErrors() throws {
        let temp = try TempStore()
        let repo = try temp.makeDir("r")
        let session = temp.session(cwd: repo, repos: [repo: []])
        #expect(errorMessage { try session.call(name: "get_project") }?.contains("isn't in a tracked project") == true)
        _ = try session.call(name: "add_project")
        #expect(errorMessage { try session.call(name: "update_project") }?.contains("Nothing to update") == true)
        #expect(errorMessage { try session.call(name: "update_project", arguments: ["done_kind": "vibes"]) }?
            .contains("Valid kinds: pr, commit, manual") == true)
        #expect(errorMessage { try session.call(name: "update_project", arguments: ["max_parallel": 0]) }?
            .contains("between 1 and 16") == true)
        #expect(errorMessage { try session.call(name: "update_project", arguments: ["use_worktree": "maybe"]) }?
            .contains("true or false") == true)
        #expect(errorMessage { try session.call(name: "update_project", arguments: ["name": " "]) }?
            .contains("must not be empty") == true)
        #expect(errorMessage { try session.call(name: "get_project", arguments: ["project": "nope"]) }?
            .contains("No project named") == true)
        // By name from anywhere.
        let elsewhere = temp.session(cwd: temp.dir.path)
        #expect(try jsonBody(try elsewhere.call(name: "get_project", arguments: ["project": "r"]))["name"] as? String == "r")
    }
}
