import Foundation
import ForemanStore
import GRDB
import Testing

@Suite final class DependencyStoreTests {
    let dir: URL
    let store: FeatureStore
    let project: Int64

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-deps-\(UUID().uuidString)")
        store = try FeatureStore(path: dir.appendingPathComponent("foreman.db").path)
        project = try store.addProject(Project(name: "p", repoPath: dir.appendingPathComponent("p").path)).id!
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func feature(_ title: String = "F", _ status: FeatureStatus = .ready) throws -> Int64 {
        try store.createFeature(projectId: project, title: title, status: status).id!
    }

    func edgeCount() throws -> Int {
        try store.dbPool.read { db in try FeatureDependency.fetchCount(db) }
    }

    @Test func addingAndRemovingABlockerIsNotedOnce() throws {
        let a = try feature("Schema")
        let b = try feature("API")

        #expect(try store.addDependency(featureId: b, blockedBy: a, author: "user"))
        #expect(try !store.addDependency(featureId: b, blockedBy: a, author: "user"), "adding it twice changes nothing")
        #expect(try store.dependencyGraph().blockers(of: b) == [a])
        #expect(try store.dependencyGraph().dependents(of: a) == [b])
        let added = try store.notes(featureId: b)
        #expect(added.map(\.body) == ["Blocked by #\(a) Schema."])
        #expect(added.map(\.author) == ["user"])
        #expect(try store.notes(featureId: a).isEmpty)

        #expect(try store.removeDependency(featureId: b, blockedBy: a, author: "claude:abc"))
        #expect(try !store.removeDependency(featureId: b, blockedBy: a, author: "claude:abc"))
        #expect(try store.dependencyGraph().blockers(of: b).isEmpty)
        let notes = try store.notes(featureId: b)
        #expect(notes.map(\.body) == ["Blocked by #\(a) Schema.", "No longer blocked by #\(a) Schema."])
        #expect(notes.last?.author == "claude:abc")
    }

    @Test func selfDependenciesAndLoopsAreRefusedWithoutWriting() throws {
        let a = try feature("A")
        let b = try feature("B")
        let c = try feature("C")
        try store.addDependency(featureId: b, blockedBy: a, author: "user")
        try store.addDependency(featureId: c, blockedBy: b, author: "user")

        #expect(throws: StoreError.selfDependency(a)) { try store.addDependency(featureId: a, blockedBy: a, author: "user") }
        #expect(throws: StoreError.dependencyCycle(featureId: a, blockedBy: c)) {
            try store.addDependency(featureId: a, blockedBy: c, author: "user")
        }
        #expect(throws: StoreError.dependencyCycle(featureId: a, blockedBy: b)) {
            try store.addDependency(featureId: a, blockedBy: b, author: "user")
        }
        #expect(try edgeCount() == 2)
        #expect(try store.notes(featureId: a).isEmpty)
        #expect(throws: StoreError.noSuchFeature(999)) { try store.addDependency(featureId: a, blockedBy: 999, author: "user") }
    }

    @Test func theSchemaRefusesASelfEdgeToo() throws {
        let a = try feature()
        #expect(throws: DatabaseError.self) {
            try self.store.dbPool.write { db in try FeatureDependency(featureId: a, blockedBy: a).insert(db) }
        }
    }

    @Test func deletingAFeatureRemovesItsEdges() throws {
        let a = try feature()
        let b = try feature()
        let c = try feature()
        try store.addDependency(featureId: b, blockedBy: a, author: "user")
        try store.addDependency(featureId: c, blockedBy: b, author: "user")
        try store.deleteFeature(id: b)
        #expect(try edgeCount() == 0)
        #expect(try store.dependencyGraph().isBlocked(c) == false)
    }

    @Test func createFeatureCanStartBlocked() throws {
        let a = try feature("Schema")
        let b = try feature("Model")
        let c = try store.createFeature(projectId: project, title: "UI", blockedBy: [b, a, a], createdBy: "claude").id!
        #expect(try store.dependencyGraph().blockers(of: c) == [a, b])
        #expect(try store.notes(featureId: c).map(\.body) == ["Blocked by #\(a) Schema.", "Blocked by #\(b) Model."])

        // A missing blocker writes nothing at all, not even the feature.
        let before = try store.features().count
        #expect(throws: StoreError.noSuchFeature(999)) {
            try store.createFeature(projectId: project, title: "Orphan", blockedBy: [999])
        }
        #expect(try store.features().count == before)
    }

    @Test func detailListsBothDirectionsAcrossProjects() throws {
        let other = try store.addProject(Project(name: "q", repoPath: dir.appendingPathComponent("q").path)).id!
        let api = try store.createFeature(projectId: other, title: "API", status: .review).id!
        let mid = try feature("Client")
        let top = try feature("Screen")
        try store.addDependency(featureId: mid, blockedBy: api, author: "user")
        try store.addDependency(featureId: top, blockedBy: mid, author: "user")

        let detail = try #require(try store.detail(featureId: mid))
        #expect(detail.blockedBy == [FeatureRef(id: api, title: "API", status: .review, projectId: other)])
        #expect(detail.blocks.map(\.id) == [top])
        #expect(try store.detail(featureId: api)?.blockedBy.isEmpty == true)
    }

    @Test func theGraphSeesStatusChanges() throws {
        let a = try feature()
        let b = try feature()
        try store.addDependency(featureId: b, blockedBy: a, author: "user")
        #expect(try store.dependencyGraph().openBlockers(of: b) == [a])
        try store.updateFeature(id: a, FeatureChange(status: .done), author: "user", enforceContract: false)
        let graph = try store.dependencyGraph()
        #expect(graph.openBlockers(of: b).isEmpty)
        #expect(!graph.isBlocked(b))
    }
}

@Suite struct DependencyGraphTests {
    let graph = DependencyGraph(
        edges: [(2, 1), (3, 2), (3, 4), (5, 6)],
        statuses: [1: .review, 2: .ready, 3: .idea, 4: .done, 5: .ready, 6: .dropped])

    @Test func openDoneAndDroppedBlockers() {
        #expect(graph.blockers(of: 3) == [2, 4])
        #expect(graph.openBlockers(of: 3) == [2], "done clears a blocker")
        #expect(graph.openBlockers(of: 2) == [1], "review doesn't")
        #expect(graph.openBlockers(of: 5).isEmpty)
        #expect(graph.droppedBlockers(of: 5) == [6])
        #expect(graph.isBlocked(5), "a dropped blocker never clears")
        #expect(graph.isBlocked(3))
        #expect(!graph.isBlocked(1))
        #expect(!graph.isBlocked(4))
    }

    @Test func dependents() {
        #expect(graph.dependents(of: 2) == [3])
        #expect(graph.dependents(of: 1) == [2])
        #expect(graph.dependents(of: 3).isEmpty)
    }

    @Test func cycles() {
        #expect(graph.wouldCreateCycle(featureId: 1, blockedBy: 3), "3 waits on 2, which waits on 1")
        #expect(graph.wouldCreateCycle(featureId: 1, blockedBy: 1))
        #expect(!graph.wouldCreateCycle(featureId: 3, blockedBy: 1), "a second path the same way is fine")
        #expect(!graph.wouldCreateCycle(featureId: 1, blockedBy: 5))
    }

    @Test func anUnknownBlockerCountsAsOpen() {
        let graph = DependencyGraph(blockedBy: [1: [9]], statuses: [1: .ready])
        #expect(graph.openBlockers(of: 1) == [9])
        #expect(graph.isBlocked(1))
    }
}
