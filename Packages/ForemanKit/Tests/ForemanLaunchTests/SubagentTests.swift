import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

/// The subagent policy, custom agents and main agent on the command line.
@Suite struct SubagentCommandTests {
    let session = UUID(uuidString: "0F8E2C1A-9B3D-4E5F-A6B7-C8D9E0F1A2B3")!
    let feature = Feature(id: 12, projectId: 1, title: "Add dark mode", status: .ready)
    let plain = Project(id: 1, name: "P", repoPath: "/r", useWorktree: false)

    func start(
        _ feature: Feature? = nil, project: Project? = nil, batch: SessionSettings = .none,
        global: SessionSettings = .none, discovered: [String] = []
    ) -> LaunchSpec {
        ClaudeCommand.start(
            feature: feature ?? self.feature, project: project ?? plain, sessionId: session, databasePath: "/db",
            batch: batch, global: global, discoveredAgents: discovered)
    }

    /// The words between `claude` and `--dangerously-skip-permissions`, as the shell sees them; and checks the prompt
    /// is still the last word.
    func options(_ spec: LaunchSpec, project: Project? = nil, feature: Feature? = nil) throws -> [String] {
        let words = try shellWords(spec.commandLine)
        let claude = try #require(words.firstIndex(of: "claude"))
        let skip = try #require(words.firstIndex(of: "--dangerously-skip-permissions"))
        #expect(words.last == ClaudeCommand.prompt(feature: feature ?? self.feature, project: project ?? plain))
        #expect(words[words.count - 3] == "--session-id")
        return Array(words[(claude + 1)..<skip])
    }

    @Test func nothingSetLeavesTheLineUnchanged() throws {
        let expected = "env FOREMAN_FEATURE_ID=12 FOREMAN_SESSION_ID=0f8e2c1a-9b3d-4e5f-a6b7-c8d9e0f1a2b3 FOREMAN_DB=/db "
            + "claude --dangerously-skip-permissions -n 'foreman #12 Add dark mode' "
            + "--session-id 0f8e2c1a-9b3d-4e5f-a6b7-c8d9e0f1a2b3 "
            + ClaudeCommand.shellQuote(ClaudeCommand.prompt(feature: feature, project: plain))
        #expect(start().commandLine == expected)
        #expect(start(discovered: ["mine"]).commandLine == expected)
        #expect(start().settings.subagents == nil)
        // An explicit "Allowed" passes no flags either (it only overrides a lower level).
        let allowed = start(project: Project(id: 1, name: "P", repoPath: "/r", useWorktree: false, subagents: .allowed))
        #expect(allowed.commandLine == expected)
        #expect(allowed.settings.subagents == .allowed)
    }

    @Test func offDeniesTheAgentTool() throws {
        let spec = start(global: SessionSettings(subagents: .off))
        #expect(try options(spec) == ["--disallowedTools", "Agent"])
        #expect(spec.commandLine.contains(" claude --disallowedTools Agent --dangerously-skip-permissions "))
        #expect(spec.settings.subagents == .off)
        // So does an "only" list with no types.
        #expect(try options(start(global: SessionSettings(subagents: .only([]))))
            == ["--disallowedTools", "Agent"])
    }

    @Test func onlyDeniesEveryOtherKnownTypeAndAdvises() throws {
        let project = Project(
            id: 1, name: "P", repoPath: "/r", useWorktree: false, subagents: .only(["explore", "reviewer"]),
            customAgents: #"{"reviewer": {"description": "R", "prompt": "p"}, "writer": {"description": "W", "prompt": "p"}}"#)
        let spec = start(project: project, discovered: ["frontend-designer", "Plan"])
        let words = try options(spec, project: project)
        let denied = AgentCatalog.builtIn.filter { $0 != "Explore" } + ["writer", "frontend-designer"]
        let agentsIndex = try #require(words.firstIndex(of: "--agents"))
        #expect(words[agentsIndex + 2] == "--disallowedTools")
        #expect(Array(words[(agentsIndex + 3)..<(agentsIndex + 3 + denied.count)]) == denied.map { "Agent(\($0))" })
        #expect(words.suffix(2) == [
            "--append-system-prompt", ClaudeCommand.subagentAdvice(["explore", "reviewer"]),
        ])
        #expect(spec.commandLine.contains(" 'Agent(general-purpose)' "))
        #expect(!spec.commandLine.contains("Agent(Explore)") && !spec.commandLine.contains("Agent(reviewer)"))
        #expect(spec.settings.subagents == .only(["explore", "reviewer"]))
    }

    @Test func layeringOrderIsFeatureBatchProjectGlobal() throws {
        let project = Project(id: 1, name: "P", repoPath: "/r", useWorktree: false, subagents: .only(["Plan"]))
        var own = feature
        own.subagents = .allowed
        let global = SessionSettings(subagents: .off)
        let batch = SessionSettings(subagents: .only(["Explore"]))
        #expect(start(own, project: project, batch: batch, global: global).settings.subagents == .allowed)
        #expect(start(project: project, batch: batch, global: global).settings.subagents == .only(["Explore"]))
        #expect(start(project: project, global: global).settings.subagents == .only(["Plan"]))
        #expect(start(global: global).settings.subagents == .off)
        // The feature's "Allowed" beats an "Off" below it: no flags at all.
        #expect(!start(own, project: project, batch: batch, global: global).commandLine.contains("--disallowedTools"))
    }

    @Test func customAgentsJSONIsQuotedIntoOneWord() throws {
        let json = """
            {
              "it's-me": {
                "description": "Says \\"hi\\" & $HOME `date`",
                "prompt": "Line one\\nline two; rm -rf / # not run",
                "tools": ["Read", "Bash(git *)"]
              }
            }
            """
        let project = Project(
            id: 1, name: "P", repoPath: "/r", useWorktree: false, customAgents: json, mainAgent: "it's-me")
        let spec = start(project: project)
        #expect(!spec.commandLine.contains("\n"))
        let words = try options(spec, project: project)
        #expect(words.count == 4)
        #expect(words[0] == "--agents")
        #expect(words[2] == "--agent")
        #expect(words[3] == "it's-me")
        // The shell hands claude exactly the JSON object that was saved.
        let passed = try JSONSerialization.jsonObject(with: Data(words[1].utf8)) as? NSDictionary
        let saved = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary
        #expect(passed == saved)
        // No policy: nothing denied.
        #expect(!spec.commandLine.contains("--disallowedTools"))
    }

    @Test func projectAgentsReplaceTheExtraArgsCopies() throws {
        let project = Project(
            id: 1, name: "P", repoPath: "/r", useWorktree: false,
            extraClaudeArgs: #"--agents '{"x": {}}' --agent=x --add-dir ../a"#,
            customAgents: #"{"y": {"description": "Y", "prompt": "p"}}"#, mainAgent: "y")
        let words = try options(start(project: project), project: project)
        #expect(words == ["--add-dir", "../a", "--agents", #"{"y":{"description":"Y","prompt":"p"}}"#, "--agent", "y"])

        // Without project agents, the extra args' copies stay.
        var bare = project
        bare.customAgents = ""
        bare.mainAgent = nil
        #expect(try options(start(project: bare), project: bare)
            == ["--agents", #"{"x": {}}"#, "--agent=x", "--add-dir", "../a"])
    }

    @Test func adviceMergesWithALiteralAppendedSystemPrompt() throws {
        let policy = SessionSettings(subagents: .only(["Plan"]))
        var project = Project(
            id: 1, name: "P", repoPath: "/r", useWorktree: false,
            extraClaudeArgs: #"--append-system-prompt "Be brief." --verbose"#)
        var words = try options(start(project: project, global: policy), project: project)
        #expect(words.first == "--verbose")
        #expect(words.filter { $0 == "--append-system-prompt" }.count == 1)
        #expect(words.last == "Be brief. " + ClaudeCommand.subagentAdvice(["Plan"]))

        // One the shell would expand stays as typed, and the advice is dropped (claude keeps only the last one).
        project.extraClaudeArgs = #"--append-system-prompt "$PROMPT""#
        words = try options(start(project: project, global: policy), project: project)
        #expect(words.filter { $0 == "--append-system-prompt" }.count == 1)
        #expect(start(project: project, global: policy).commandLine.contains(#" --append-system-prompt "$PROMPT" "#))
        #expect(words.contains("--disallowedTools"))

        // Other policies leave it alone.
        project.extraClaudeArgs = #"--append-system-prompt "Be brief.""#
        #expect(start(project: project, global: SessionSettings(subagents: .off)).commandLine
            .contains(#"claude --append-system-prompt "Be brief." --disallowedTools Agent "#))
    }

    @Test func resumeReusesTheRecordedPolicy() throws {
        let project = Project(id: 1, name: "P", repoPath: "/r", useWorktree: false, subagents: .allowed)
        let run = Run(featureId: 12, sessionId: "abc", workingDirectory: "/r", subagents: .only(["Plan"]))
        let spec = ClaudeCommand.resume(
            run: run, feature: feature, project: project, databasePath: "/db", discoveredAgents: ["mine"])
        let words = try shellWords(spec.commandLine)
        #expect(words.suffix(3) == ["--dangerously-skip-permissions", "--resume", "abc"])
        #expect(words.contains("Agent(mine)") && words.contains("Agent(Explore)") && !words.contains("Agent(Plan)"))
        #expect(spec.settings.subagents == .only(["Plan"]))

        let off = Run(featureId: 12, sessionId: "abc", workingDirectory: "/r", subagents: .off)
        #expect(ClaudeCommand.resume(run: off, feature: feature, project: project, databasePath: "/db").commandLine
            .hasSuffix(" claude --disallowedTools Agent --dangerously-skip-permissions --resume abc"))
        // A run from before subagents passes nothing, whatever the project says now.
        let old = Run(featureId: 12, sessionId: "abc", workingDirectory: "/r")
        var offProject = project
        offProject.subagents = .off
        #expect(!ClaudeCommand.resume(run: old, feature: feature, project: offProject, databasePath: "/db")
            .commandLine.contains("--disallowedTools"))
    }
}

@Suite struct AgentCatalogTests {
    @Test func discoversUserAndRepoAgents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-agents-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let repo = root.appendingPathComponent("repo")
        func write(_ base: URL, _ path: String, _ text: String) throws {
            let file = base.appendingPathComponent(".claude/agents/\(path)")
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        try write(home, "designer.md", "---\nname: frontend-designer\ndescription: x\n---\nBody")
        try write(home, "nested/quoted.md", "---\ndescription: y\nname: \"quoted one\"\n---\n")
        try write(repo, "plain.md", "No frontmatter")
        try write(repo, "late.md", "---\ndescription: z\n---\nname: not-this\n")
        try write(repo, "notes.txt", "---\nname: ignored\n---\n")

        #expect(AgentCatalog.discover(repoPath: repo.path, home: home.path)
            == ["frontend-designer", "late", "plain", "quoted one"])
        #expect(AgentCatalog.discover(repoPath: root.appendingPathComponent("none").path, home: repo.path)
            == ["late", "plain"])
    }

    @Test func knownAndDeniedTypes() {
        let project = Project(
            name: "P", repoPath: "/r", customAgents: #"{"explore": {"description": "x", "prompt": "p"}, "z": {"description": "x", "prompt": "p"}}"#)
        let known = AgentCatalog.knownTypes(project: project, discovered: ["z", "Mine"])
        #expect(known == AgentCatalog.builtIn + ["z", "Mine"])
        #expect(AgentCatalog.deniedTypes(.only(["PLAN", "mine"]), known: known)
            == AgentCatalog.builtIn.filter { $0 != "Plan" } + ["z"])
        #expect(AgentCatalog.deniedTypes(.off, known: known).isEmpty)
        #expect(AgentCatalog.deniedTypes(.only([]), known: known).isEmpty)
        #expect(AgentCatalog.deniedTypes(.allowed, known: known).isEmpty)
    }
}

@MainActor
@Suite struct CoordinatorSubagentTests {
    let temp: TempStore
    let launcher = FakeLauncher()
    let coordinator: ExecutionCoordinator

    init() throws {
        temp = try TempStore()
        coordinator = ExecutionCoordinator(store: temp.store, launcher: launcher, prChecker: FakePRChecker())
        coordinator.trustCheck = { _ in true }
    }

    var store: FeatureStore { temp.store }

    @Test func runRecordsThePolicyAndResumeReusesIt() async throws {
        let p = try store.addProject(
            Project(name: "Alpha", repoPath: temp.dir.appendingPathComponent("Alpha").path, subagents: .only(["Plan"])))
        var asked: [String] = []
        coordinator.discoverAgents = { path in
            asked.append(path)
            return ["mine"]
        }
        let f = try store.createFeature(projectId: p.id!, title: "Thing", status: .ready).id!

        try await coordinator.execute(featureId: f)
        #expect(try store.runs(featureId: f).first?.subagents == .only(["Plan"]))
        #expect(asked == [p.repoPath])
        let first = try #require(await launcher.openCalls.last?.specs.first?.commandLine)
        #expect(first.contains("'Agent(mine)'") && !first.contains("Agent(Plan)"))

        // The project changes; the resumed session keeps its policy.
        var changed = p
        changed.subagents = .off
        try store.updateProject(changed)
        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        try await coordinator.resume(featureId: f)
        #expect(try store.runs(featureId: f).map(\.subagents) == [.only(["Plan"]), .only(["Plan"])])
        let resumed = try #require(await launcher.openCalls.last?.specs.first?.commandLine)
        #expect(resumed.contains("'Agent(mine)'") && resumed.contains("--resume"))

        // A fresh Execute picks up the new one.
        await launcher.close("term-2")
        await coordinator.refreshLiveness()
        try await coordinator.execute(featureId: f)
        #expect(try store.runs(featureId: f).last?.subagents == .off)
        #expect(await launcher.openCalls.last?.specs.first?.commandLine.contains(" --disallowedTools Agent ") == true)
    }

    @Test func batchPolicyAppliesToQueuedFeatures() async throws {
        let p = try store.addProject(
            Project(name: "Alpha", repoPath: temp.dir.appendingPathComponent("Alpha").path, maxParallel: 1))
        let a = try store.createFeature(projectId: p.id!, title: "A", status: .ready).id!
        let b = try store.createFeature(projectId: p.id!, title: "B", status: .ready, subagents: .allowed).id!
        let c = try store.createFeature(projectId: p.id!, title: "C", status: .ready).id!
        let batch = SessionSettings(subagents: .off)
        try await coordinator.execute(try coordinator.plan(featureIds: [a, b, c]), settings: batch)
        #expect(try store.runs(featureId: a).first?.subagents == .off)
        #expect(coordinator.queuedSettings[c] == batch)

        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        #expect(try store.runs(featureId: b).first?.subagents == .allowed)
        await launcher.close("term-2")
        await coordinator.refreshLiveness()
        #expect(try store.runs(featureId: c).first?.subagents == .off)
    }
}
