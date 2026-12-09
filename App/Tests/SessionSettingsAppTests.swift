import ForemanLaunch
import ForemanStore
import Foundation
import Testing
@testable import Foreman

/// Model and effort through the app: creating features with them, the batch override, and the layers the UI shows.
@MainActor
@Suite struct SessionSettingsAppTests {
    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    @Test func createFeatureStoresItsSettings() throws {
        let temp = try TempModel()
        let p = try temp.addProject("p")
        let created = try #require(temp.model.createFeature(
            projectId: p, title: "New", body: "", acceptance: "", priority: 0, status: .ready,
            settings: SessionSettings(model: " opus ", effort: .high)))
        #expect(try temp.store.feature(id: created.key)?.sessionSettings == SessionSettings(model: "opus", effort: .high))
    }

    @Test func settingLayersShowWhatApplies() throws {
        let temp = try TempModel()
        let p = try temp.addProject("p")
        var project = try #require(temp.model.project(id: p))
        project.model = "haiku"
        project.effort = .low
        temp.model.updateProject(project)
        let feature = try temp.store.createFeature(projectId: p, title: "f", effort: .max)
        temp.model.reload()

        let layers = temp.model.settingLayers(feature: feature, projectId: p, batch: SessionSettings(model: "sonnet"))
        #expect(layers.model.resolved == "sonnet")
        #expect(layers.model.inherited(below: .batch)?.value == "haiku")
        #expect(layers.effort.resolved == .max)
        #expect(layers.effort.inherited(below: .feature)?.level == .project)
        // Tests never read the user's own global defaults.
        #expect(layers.model.global == nil)
        #expect(inheritedPrompt(layers.model, below: .feature) { $0 } == "Batch (sonnet)")
        #expect(inheritedPrompt(SettingLayers<String>(), below: .feature) { $0 } == "Claude's default")
    }

    @Test func bulkStartPassesTheBatchSettings() async throws {
        let launcher = FakeLauncher()
        let temp = try TempModel(launcher: launcher)
        temp.model.simulatedLiveIds = nil
        let p = try temp.addProject("repo")
        let ids = try (1...2).map { try temp.store.createFeature(projectId: p, title: "F\($0)", status: .ready).key }
        temp.model.reload()

        temp.model.requestExecute(featureIds: ids)
        guard case .bulkExecute(let plan) = temp.model.activeSheet else {
            Issue.record("expected the bulk sheet")
            return
        }
        temp.model.start(plan, settings: SessionSettings(model: "claude-opus-5-5[1m]", effort: .xhigh))
        try await eventually { launcher.openedSpecs.count == 2 }
        for spec in launcher.openedSpecs {
            #expect(spec.commandLine.contains(" --model 'claude-opus-5-5[1m]' --effort xhigh "))
        }
        for id in ids {
            #expect(try temp.store.runs(featureId: id).first?.sessionSettings
                == SessionSettings(model: "claude-opus-5-5[1m]", effort: .xhigh))
        }
    }

    @Test func subagentLayersAndTheBatchPolicy() async throws {
        let launcher = FakeLauncher()
        let temp = try TempModel(launcher: launcher)
        temp.model.simulatedLiveIds = nil
        let p = try temp.addProject("repo")
        var project = try #require(temp.model.project(id: p))
        project.subagents = .only(["Plan"])
        temp.model.updateProject(project)
        let own = try temp.store.createFeature(projectId: p, title: "Own", status: .ready, subagents: .allowed)
        let plain = try temp.store.createFeature(projectId: p, title: "Plain", status: .ready)
        temp.model.reload()

        let layers = temp.model.settingLayers(feature: plain, projectId: p, batch: SessionSettings(subagents: .off))
        #expect(layers.subagents.resolved == .off)
        #expect(inheritedPrompt(layers.subagents, below: .batch, describe: \.summary) == "Project default (Only Plan)")
        #expect(temp.model.settingLayers(feature: own, projectId: p).subagents.winner?.level == .feature)
        // Tests never read the user's agent files.
        #expect(temp.model.knownAgentTypes(project: project) == AgentCatalog.builtIn)

        temp.model.requestExecute(featureIds: [own.key, plain.key])
        guard case .bulkExecute(let plan) = temp.model.activeSheet else {
            Issue.record("expected the bulk sheet")
            return
        }
        temp.model.start(plan, settings: SessionSettings(subagents: .off))
        try await eventually { launcher.openedSpecs.count == 2 }
        #expect(try temp.store.runs(featureId: own.key).first?.subagents == .allowed)
        #expect(try temp.store.runs(featureId: plain.key).first?.subagents == .off)
        let lines = launcher.openedSpecs.map(\.commandLine)
        #expect(lines.filter { $0.contains(" --disallowedTools Agent ") }.count == 1)
    }

    @Test func invalidCustomAgentsAreRefusedWithTheParseError() throws {
        let temp = try TempModel()
        let p = try temp.addProject("p")
        var project = try #require(temp.model.project(id: p))
        project.customAgents = #"{"reviewer": {"description": "R" "prompt": "p"}}"#
        project.name = "Renamed"
        temp.model.updateProject(project)
        let message = try #require(temp.model.errorMessage)
        #expect(message.hasPrefix("Not valid JSON: ") && message.contains("line 1"), "\(message)")
        #expect(temp.model.project(id: p)?.name == "p")
        #expect(temp.model.project(id: p)?.customAgents == "")

        temp.model.errorMessage = nil
        project.customAgents = #"{"reviewer": {"description": "R", "prompt": "p"}}"#
        project.mainAgent = "reviewer"
        temp.model.updateProject(project)
        #expect(temp.model.errorMessage == nil)
        #expect(temp.model.project(id: p)?.mainAgent == "reviewer")
        #expect(temp.model.knownAgentTypes(project: temp.model.project(id: p)) == AgentCatalog.builtIn + ["reviewer"])
    }

    @Test func globalSubagentDefaultComesFromSettings() throws {
        let defaults = try #require(UserDefaults(suiteName: "foreman-tests-\(UUID().uuidString)"))
        #expect(AppSettings.globalSettings(defaults).subagents == nil)
        defaults.set("only:Explore,Plan", forKey: AppSettings.defaultSubagentsKey)
        #expect(AppSettings.globalSettings(defaults).subagents == .only(["Explore", "Plan"]))
        defaults.set("nonsense", forKey: AppSettings.defaultSubagentsKey)
        #expect(AppSettings.globalSettings(defaults).subagents == nil)
    }

    @Test func subagentSummaries() {
        #expect(SubagentPolicyText.short(nil) == nil)
        #expect(SubagentPolicyText.short(.off) == "subagents off")
        #expect(SubagentPolicyText.short(.only([])) == "subagents off")
        #expect(SubagentPolicyText.short(.only(["Explore", "Plan"])) == "subagents: Explore, Plan")
        #expect(SubagentPolicyText.enforcement(.allowed) == nil)
        #expect(SubagentPolicyText.enforcement(.off)?.hasPrefix("Enforced") == true)
        #expect(SubagentPolicyText.enforcement(.only(["Plan"]))?.contains("advised") == true)
    }
}
