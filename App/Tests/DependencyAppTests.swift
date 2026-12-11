import ForemanLaunch
import ForemanStore
import Foundation
import Testing
@testable import Foreman

@MainActor
@Suite struct DependencyAppTests {
    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    @Test func blockersAreAddedRemovedAndShownUntilDone() throws {
        let temp = try TempModel()
        let model = temp.model
        let p = try temp.addProject("repo")
        let a = try temp.store.createFeature(projectId: p, title: "A", status: .ready).key
        let b = try temp.store.createFeature(projectId: p, title: "B", status: .ready).key
        let c = try temp.store.createFeature(projectId: p, title: "C", status: .ready).key
        let old = try temp.store.createFeature(projectId: p, title: "Old", status: .dropped).key
        model.reload()

        #expect(model.blockerCandidates(for: b).map(\.key) == [a, c], "not itself, nor a closed feature")
        model.addBlocker(featureId: b, blockedBy: a)
        model.addBlocker(featureId: c, blockedBy: b)
        #expect(model.pendingBlockers(b) == [a])
        #expect(model.pendingBlockers(c) == [b])
        #expect(model.pendingBlockers(a).isEmpty)
        #expect(model.blockerCandidates(for: a).isEmpty, "b and c already wait on a: either would make a loop")
        #expect(model.blockerCandidates(for: c).map(\.key) == [a])

        model.featureSelection = [b]
        #expect(model.selectedDetail?.blockedBy.map(\.id) == [a])
        #expect(model.selectedDetail?.blocks.map(\.id) == [c])

        model.setStatus(featureId: a, to: .done)
        model.confirmOverride(try #require(model.pendingOverride))
        #expect(model.pendingBlockers(b).isEmpty, "a done blocker clears")

        model.removeBlocker(featureId: c, blockedBy: b)
        #expect(model.pendingBlockers(c).isEmpty)
        #expect(model.pendingBlockers(old).isEmpty)
        #expect(model.errorMessage == nil)
    }

    @Test func aStoreRefusalIsShown() throws {
        let temp = try TempModel()
        let model = temp.model
        let p = try temp.addProject("repo")
        let a = try temp.store.createFeature(projectId: p, title: "A").key
        let b = try temp.store.createFeature(projectId: p, title: "B").key
        model.addBlocker(featureId: b, blockedBy: a)
        model.addBlocker(featureId: a, blockedBy: b)
        #expect(model.errorMessage?.contains("would make a loop") == true)
    }

    @Test func executingABlockedFeatureAsksFirst() async throws {
        let launcher = FakeLauncher()
        let temp = try TempModel(launcher: launcher)
        let model = temp.model
        model.simulatedLiveIds = nil
        let p = try temp.addProject("repo")
        let a = try temp.store.createFeature(projectId: p, title: "A", status: .review).key
        let b = try temp.store.createFeature(projectId: p, title: "B", status: .ready, blockedBy: [a]).key
        model.reload()

        model.requestExecute(featureIds: [b])
        let pending = try #require(model.pendingBlockedExecute)
        #expect(pending.featureId == b)
        #expect(pending.message.contains("#\(a) (Review)"))
        #expect(launcher.openedSpecs.isEmpty)

        model.confirmBlockedExecute(pending)
        #expect(model.pendingBlockedExecute == nil)
        try await eventually { launcher.openedSpecs.count == 1 }
        #expect(launcher.openedSpecs.first?.environment[ClaudeCommand.featureIdKey] == String(b))
    }
}
