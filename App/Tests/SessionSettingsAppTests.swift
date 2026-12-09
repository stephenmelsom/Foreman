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
}
