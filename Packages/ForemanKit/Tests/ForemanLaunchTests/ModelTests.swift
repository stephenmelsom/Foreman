import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

/// `--model` / `--effort`: resolution (feature > batch > project > global > none), the command lines, and what runs
/// record.
@Suite struct ClaudeCommandSettingsTests {
    let session = UUID(uuidString: "0F8E2C1A-9B3D-4E5F-A6B7-C8D9E0F1A2B3")!

    func feature(model: String? = nil, effort: ClaudeEffort? = nil) -> Feature {
        Feature(id: 12, projectId: 1, title: "Add dark mode", status: .ready, model: model, effort: effort)
    }

    func project(model: String? = nil, effort: ClaudeEffort? = nil, extra: String = "") -> Project {
        Project(id: 1, name: "P", repoPath: "/r", useWorktree: false, extraClaudeArgs: extra, model: model, effort: effort)
    }

    func resolve(
        feature f: Feature, batch: SessionSettings = .none, project p: Project, global: SessionSettings = .none
    ) -> SessionSettings {
        ClaudeCommand.resolveSettings(feature: f, batch: batch, project: p, global: global)
    }

    @Test func modelResolutionOrderIsFeatureBatchProjectGlobalNone() {
        let batch = SessionSettings(model: "sonnet")
        let global = SessionSettings(model: "fable")
        let p = project(model: "haiku")
        #expect(resolve(feature: feature(model: "opus"), batch: batch, project: p, global: global).model == "opus")
        #expect(resolve(feature: feature(), batch: batch, project: p, global: global).model == "sonnet")
        #expect(resolve(feature: feature(), project: p, global: global).model == "haiku")
        #expect(resolve(feature: feature(), project: project(), global: global).model == "fable")
        #expect(resolve(feature: feature(), project: project()).model == nil)
    }

    @Test func effortResolutionOrderIsFeatureBatchProjectGlobalNone() {
        let batch = SessionSettings(effort: .high)
        let global = SessionSettings(effort: .low)
        let p = project(effort: .medium)
        #expect(resolve(feature: feature(effort: .max), batch: batch, project: p, global: global).effort == .max)
        #expect(resolve(feature: feature(), batch: batch, project: p, global: global).effort == .high)
        #expect(resolve(feature: feature(), project: p, global: global).effort == .medium)
        #expect(resolve(feature: feature(), project: project(), global: global).effort == .low)
        #expect(resolve(feature: feature(), project: project()).effort == nil)
    }

    /// Model and effort resolve independently: a level that sets one doesn't hide the other's lower levels.
    @Test func settingsResolveIndependently() {
        let resolved = resolve(
            feature: feature(model: "opus"), batch: SessionSettings(effort: .xhigh), project: project(model: "haiku", effort: .low))
        #expect(resolved == SessionSettings(model: "opus", effort: .xhigh))
    }

    @Test func blankModelsAreSkippedAndValuesTrimmedAndSanitized() {
        #expect(resolve(
            feature: feature(model: " "), batch: SessionSettings(model: "\n"), project: project(model: "\u{15}"),
            global: SessionSettings(model: " sonnet ")).model == "sonnet")
        #expect(resolve(feature: feature(model: ""), project: project(model: "")).model == nil)
        #expect(resolve(feature: feature(model: "op\u{1B}us"), project: project()).model == "op us")
    }

    @Test func settingLayersReportTheWinnerAndWhatIsInherited() {
        let layers = SettingLayers(feature: nil, batch: "b", project: "p", global: "g")
        #expect(layers.winner?.level == .batch)
        #expect(layers.resolved == "b")
        #expect(layers.inherited(below: .feature)?.value == "b")
        #expect(layers.inherited(below: .batch)?.level == .project)
        #expect(layers.inherited(below: .global) == nil)
        #expect(SettingLayers<String>().resolved == nil)
    }

    @Test func nothingSetLeavesTheLineAsBefore() throws {
        let spec = ClaudeCommand.start(feature: feature(), project: project(), sessionId: session, databasePath: "/db")
        #expect(!spec.commandLine.contains("--model"))
        #expect(!spec.commandLine.contains("--effort"))
        #expect(spec.settings == .none)
        #expect(Array(try shellWords(spec.commandLine)[4...5]) == ["claude", "--dangerously-skip-permissions"])

        // Options in the extra args are still passed as typed when nothing is set anywhere.
        let typed = ClaudeCommand.start(
            feature: feature(), project: project(extra: "--model opus --effort high"), sessionId: session,
            databasePath: "/db")
        #expect(Array(try shellWords(typed.commandLine)[4...9]) == [
            "claude", "--model", "opus", "--effort", "high", "--dangerously-skip-permissions",
        ])
        #expect(typed.settings == .none)
    }

    @Test func startPassesTheResolvedSettingsAfterTheExtraArgs() throws {
        let spec = ClaudeCommand.start(
            feature: feature(effort: .xhigh), project: project(model: "sonnet", extra: "--add-dir ../x ../y"),
            sessionId: session, databasePath: "/db", global: SessionSettings(model: "haiku", effort: .low))
        #expect(spec.settings == SessionSettings(model: "sonnet", effort: .xhigh))
        let words = try shellWords(spec.commandLine)
        #expect(Array(words[4...12]) == [
            "claude", "--add-dir", "../x", "../y", "--model", "sonnet", "--effort", "xhigh",
            "--dangerously-skip-permissions",
        ])
        #expect(words.last == ClaudeCommand.prompt(feature: feature(), project: project()))
    }

    /// A full model id is free text: whatever it holds, the shell sees exactly one word.
    @Test(arguments: [
        "claude-opus-5-5", "claude-opus-5-5[1m]", "it's a model", "$(touch /tmp/pwned)", "`id`", "a;b|c&d", "*",
    ])
    func freeTextModelIdIsQuotedAsOneWord(model: String) throws {
        let spec = ClaudeCommand.start(
            feature: feature(model: model), project: project(), sessionId: session, databasePath: "/db")
        let words = try shellWords(spec.commandLine)
        let flag = try #require(words.firstIndex(of: "--model"))
        #expect(words[flag + 1] == model)
        #expect(words[flag + 2] == "--dangerously-skip-permissions")
        #expect(spec.settings.model == model)
    }

    @Test func plainModelIdsAreNotQuoted() {
        let spec = ClaudeCommand.start(
            feature: feature(model: "claude-sonnet-5-5"), project: project(), sessionId: session, databasePath: "/db")
        #expect(spec.commandLine.contains(" claude --model claude-sonnet-5-5 --dangerously-skip-permissions "))
        let bracket = ClaudeCommand.start(
            feature: feature(model: "claude-opus-5-5[1m]"), project: project(), sessionId: session, databasePath: "/db")
        #expect(bracket.commandLine.contains(" --model 'claude-opus-5-5[1m]' "))
    }

    /// The explicit setting wins over the same option typed into the extra args: those words are dropped.
    @Test(arguments: [
        ("--model opus --add-dir ../x", ["--add-dir", "../x"]),
        ("--verbose --model=opus", ["--verbose"]),
        ("--model 'claude opus' --verbose --model haiku", ["--verbose"]),
        ("--append-system-prompt \"use --model carefully\" --model opus", ["--append-system-prompt", "use --model carefully"]),
    ])
    func explicitModelDropsTheExtraArgsModel(extra: String, kept: [String]) throws {
        let spec = ClaudeCommand.start(
            feature: feature(model: "sonnet"), project: project(extra: extra), sessionId: session, databasePath: "/db")
        let words = try shellWords(spec.commandLine)
        let flag = try #require(words.firstIndex(of: "--dangerously-skip-permissions"))
        #expect(Array(words[5..<flag]) == kept + ["--model", "sonnet"])
        #expect(words.filter { $0 == "--model" }.count == 1)
    }

    /// Each option is dropped only when its own setting is set.
    @Test func explicitEffortDropsOnlyTheExtraArgsEffort() throws {
        let spec = ClaudeCommand.start(
            feature: feature(effort: .low), project: project(extra: "--effort=max --model opus"), sessionId: session,
            databasePath: "/db")
        let words = try shellWords(spec.commandLine)
        #expect(Array(words[4...8]) == ["claude", "--model", "opus", "--effort", "low"])
        #expect(spec.settings == SessionSettings(effort: .low))
    }

    @Test func resumeReusesTheRunsSettingsWhateverTheSettingsSayNow() throws {
        let now = project(model: "haiku", effort: .max, extra: "--model opus --effort low --verbose")
        let run = Run(
            id: 1, featureId: 12, sessionId: "abc-123", workingDirectory: "/r", model: "claude-opus-5-5[1m]",
            effort: .medium)
        let spec = ClaudeCommand.resume(
            run: run, feature: feature(model: "sonnet", effort: .high), project: now, databasePath: "/db")
        #expect(spec.settings == SessionSettings(model: "claude-opus-5-5[1m]", effort: .medium))
        #expect(Array(try shellWords(spec.commandLine)[4...]) == [
            "claude", "--verbose", "--model", "claude-opus-5-5[1m]", "--effort", "medium",
            "--dangerously-skip-permissions", "--resume", "abc-123",
        ])

        // A run without settings (started before they existed, or with none set) resumes without them.
        let old = Run(id: 2, featureId: 12, sessionId: "abc-123", workingDirectory: "/r")
        let plain = ClaudeCommand.resume(
            run: old, feature: feature(model: "sonnet", effort: .high), project: project(), databasePath: "/db")
        #expect(plain.settings == .none)
        #expect(Array(try shellWords(plain.commandLine)[4...]) == [
            "claude", "--dangerously-skip-permissions", "--resume", "abc-123",
        ])
    }
}

@Suite struct ExtraArgsOptionTests {
    @Test func extractFindsAndRemovesAnOption() {
        let plain = ClaudeOptions.extract("--model", fromExtraArgs: "--verbose  --model opus --add-dir 'a b'")
        #expect(plain.remaining == "--verbose --add-dir 'a b'")
        #expect(plain.value == "opus")
        #expect(plain.isLiteral)

        let equals = ClaudeOptions.extract("--model", fromExtraArgs: "--model=\"claude-opus-5-5[1m]\"")
        #expect(equals.remaining == "")
        #expect(equals.value == "claude-opus-5-5[1m]")
        #expect(equals.isLiteral)

        let expanded = ClaudeOptions.extract("--effort", fromExtraArgs: "--effort $EFFORT")
        #expect(expanded.value == "$EFFORT")
        #expect(!expanded.isLiteral)

        let none = ClaudeOptions.extract("--model", fromExtraArgs: "  --add-dir   ../x ")
        #expect(none.remaining == "  --add-dir   ../x ")
        #expect(none.value == nil)

        #expect(ClaudeOptions.contains("--model", in: "--verbose --model opus"))
        #expect(ClaudeOptions.contains("--effort", in: "--effort=high"))
        #expect(!ClaudeOptions.contains("--model", in: "--append-system-prompt '--model opus'"))
        #expect(!ClaudeOptions.contains("--model", in: "--models"))
    }

    @Test func effortParsing() throws {
        #expect(try ClaudeEffort.parse(" XHigh ") == .xhigh)
        #expect(try ClaudeEffort.parse("") == nil)
        #expect(try ClaudeEffort.parse(nil) == nil)
        #expect(throws: ClaudeEffort.InvalidEffort(value: "turbo")) { try ClaudeEffort.parse("turbo") }
    }

    @Test func shellWordsMatchZsh() throws {
        for line in ["a 'b c' \"d \\\"e\\\" f\" g\\ h", "--x='1 2' --y=\"3\"", "  lead  trail  ", "''"] {
            #expect(ShellWords.split(line).map(\.value) == (try shellWords(line)), "\(line)")
        }
    }
}

@MainActor
@Suite struct CoordinatorSettingsTests {
    let temp: TempStore
    let launcher = FakeLauncher()
    let coordinator: ExecutionCoordinator

    init() throws {
        temp = try TempStore()
        coordinator = ExecutionCoordinator(store: temp.store, launcher: launcher, prChecker: FakePRChecker())
        coordinator.trustCheck = { _ in true }
    }

    var store: FeatureStore { temp.store }

    func project(model: String? = nil, effort: ClaudeEffort? = nil, cap: Int = 4) throws -> Project {
        try store.addProject(
            Project(
                name: "Alpha", repoPath: temp.dir.appendingPathComponent("Alpha").path, model: model, effort: effort,
                maxParallel: cap))
    }

    @Test func runRecordsTheSettingsAndResumeReusesThem() async throws {
        let p = try project(model: "sonnet", effort: .high)
        coordinator.globalSettings = { SessionSettings(model: "haiku", effort: .low) }
        let f = try store.createFeature(projectId: p.id!, title: "Thing", status: .ready).id!

        try await coordinator.execute(featureId: f)
        let first = try #require(try store.runs(featureId: f).first)
        #expect(first.sessionSettings == SessionSettings(model: "sonnet", effort: .high))
        #expect(await launcher.openCalls.last?.specs.first?.commandLine.contains(" --model sonnet --effort high ") == true)

        // The settings change; the resumed session keeps what it started with.
        var changed = p
        changed.model = "opus"
        changed.effort = .max
        try store.updateProject(changed)
        try store.updateFeature(id: f, FeatureChange(model: "fable", effort: .low), author: "user")
        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        try await coordinator.resume(featureId: f)
        let runs = try store.runs(featureId: f)
        #expect(runs.map(\.sessionSettings) == Array(repeating: SessionSettings(model: "sonnet", effort: .high), count: 2))
        #expect(await launcher.openCalls.last?.specs.first?.commandLine.contains(" --model sonnet --effort high ") == true)

        // A fresh Execute picks up the new settings: the feature's own win.
        await launcher.close("term-2")
        await coordinator.refreshLiveness()
        try await coordinator.execute(featureId: f)
        #expect(try store.runs(featureId: f).last?.sessionSettings == SessionSettings(model: "fable", effort: .low))
    }

    @Test func globalDefaultsApplyAndNothingSetRecordsNothing() async throws {
        let p = try project()
        let a = try store.createFeature(projectId: p.id!, title: "A", status: .ready).id!
        let b = try store.createFeature(projectId: p.id!, title: "B", status: .ready).id!
        try await coordinator.execute(featureId: a)
        #expect(try store.runs(featureId: a).first?.sessionSettings == SessionSettings.none)
        let line = try #require(await launcher.openCalls.last?.specs.first?.commandLine)
        #expect(!line.contains("--model") && !line.contains("--effort"))

        coordinator.globalSettings = { SessionSettings(model: " opus ", effort: .max) }
        try await coordinator.execute(featureId: b)
        #expect(try store.runs(featureId: b).first?.sessionSettings == SessionSettings(model: "opus", effort: .max))
    }

    @Test func batchOverrideAppliesToStartedAndQueuedFeaturesBelowTheFeaturesOwn() async throws {
        let p = try project(model: "haiku", effort: .low, cap: 2)
        let own = try store.createFeature(projectId: p.id!, title: "Own", status: .ready, model: "opus").id!
        let plain = try store.createFeature(projectId: p.id!, title: "Plain", status: .ready).id!
        let queued = try store.createFeature(projectId: p.id!, title: "Queued", status: .ready, effort: .max).id!

        let batch = SessionSettings(model: "sonnet", effort: .high)
        try await coordinator.execute(try coordinator.plan(featureIds: [own, plain, queued]), settings: batch)
        #expect(try store.runs(featureId: own).first?.sessionSettings == SessionSettings(model: "opus", effort: .high))
        #expect(try store.runs(featureId: plain).first?.sessionSettings == batch)
        #expect(coordinator.queue == [queued])
        #expect(coordinator.queuedSettings == [queued: batch])

        await launcher.close("term-1")
        await coordinator.refreshLiveness()
        #expect(try store.runs(featureId: queued).first?.sessionSettings == SessionSettings(model: "sonnet", effort: .max))
        #expect(coordinator.queuedSettings.isEmpty)
    }

    @Test func emptyBatchOverrideIsNoOverrideAndRemovingFromTheQueueForgetsIt() async throws {
        let p = try project(model: "haiku", cap: 1)
        let a = try store.createFeature(projectId: p.id!, title: "A", status: .ready).id!
        let b = try store.createFeature(projectId: p.id!, title: "B", status: .ready).id!
        try await coordinator.execute(try coordinator.plan(featureIds: [a, b]), settings: SessionSettings(model: "  "))
        #expect(try store.runs(featureId: a).first?.model == "haiku")
        #expect(coordinator.queuedSettings.isEmpty)

        let c = try store.createFeature(projectId: p.id!, title: "C", status: .ready).id!
        try await coordinator.execute(try coordinator.plan(featureIds: [c]), settings: SessionSettings(effort: .low))
        #expect(coordinator.queuedSettings == [c: SessionSettings(effort: .low)])
        coordinator.removeFromQueue(featureId: c)
        #expect(coordinator.queuedSettings.isEmpty)
    }
}
