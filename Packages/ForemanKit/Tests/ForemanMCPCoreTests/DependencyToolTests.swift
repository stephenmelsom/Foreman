import Foundation
import Testing
@testable import ForemanMCPCore
import ForemanStore

@Suite struct DependencyToolTests {
    let temp: TempStore
    let project: Int64
    let session: ForemanSession

    init() throws {
        temp = try TempStore()
        let path = try temp.makeDir("a")
        project = try temp.store.addProject(Project(name: "Alpha", repoPath: path)).id!
        session = temp.session(env: ["FOREMAN_SESSION_ID": "12345678-aaaa"], cwd: path, repos: [path: []])
    }

    var store: FeatureStore { temp.store }

    func feature(_ title: String, _ status: FeatureStatus = .ready) throws -> Int64 {
        try store.createFeature(projectId: project, title: title, status: status).id!
    }

    @Test func createFeatureTakesBlockers() throws {
        let current = try feature("Current", .inProgress)
        let out = try session.call(
            name: "create_feature", arguments: ["title": "Follow-up", "blocked_by": [.int(current)]])
        let id = try #require(try jsonBody(out)["id"] as? Int64)
        #expect(try store.dependencyGraph().blockers(of: id) == [current])
        // One id on its own works too.
        let single = try jsonBody(
            try session.call(name: "create_feature", arguments: ["title": "Another", "blocked_by": .int(current)]))
        #expect(try store.dependencyGraph().blockers(of: try #require(single["id"] as? Int64)) == [current])

        #expect(errorMessage {
            try session.call(name: "create_feature", arguments: ["title": "x", "blocked_by": ["soon"]])
        } == "`blocked_by` must be feature ids (integers).")
        #expect(errorMessage {
            try session.call(name: "create_feature", arguments: ["title": "x", "blocked_by": [.int(999)]])
        } == "No feature with id 999.")
    }

    @Test func updateFeatureAddsAndRemovesBlockers() throws {
        let a = try feature("A")
        let b = try feature("B")
        let c = try feature("C")

        let out = try session.call(
            name: "update_feature", arguments: ["id": .int(c), "add_blocked_by": [.int(a), .int(b)]])
        #expect(out.hasPrefix("Updated feature #\(c). Blocked by #\(a), #\(b):"))
        #expect(try store.notes(featureId: c).map(\.author) == ["claude:12345678", "claude:12345678"])
        #expect(try store.feature(id: c)?.status == .ready, "no field changed")

        let removed = try session.call(
            name: "update_feature", arguments: ["id": .int(c), "remove_blocked_by": [.int(a)], "priority": 2])
        #expect(removed.hasPrefix("Updated feature #\(c). Blocked by #\(b):"))
        #expect(try store.feature(id: c)?.priority == 2)
        #expect(try store.dependencyGraph().blockers(of: c) == [b])

        #expect(errorMessage {
            try session.call(name: "update_feature", arguments: ["id": .int(b), "add_blocked_by": [.int(c)]])
        } == "#\(c) already waits on #\(b), directly or through other features: blocking #\(b) on it would make a loop.")
        #expect(errorMessage { try session.call(name: "update_feature", arguments: ["id": .int(c)]) }?
            .contains("add_blocked_by or remove_blocked_by") == true)
    }

    @Test func listFeaturesShowsBlockersAndFiltersUnblocked() throws {
        let done = try feature("Done", .done)
        let review = try feature("Review", .review)
        let free = try feature("Free")
        let waiting = try feature("Waiting")
        let cleared = try feature("Cleared")
        try store.addDependency(featureId: waiting, blockedBy: review, author: "user")
        try store.addDependency(featureId: cleared, blockedBy: done, author: "user")

        let rows = try jsonRows(try session.call(name: "list_features"))
        let blockedBy = Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as! Int64, $0["blocked_by"] as? [Int64]) })
        #expect(blockedBy[waiting] == [review])
        #expect(blockedBy[cleared] == .some(nil), "a done blocker is left out")
        #expect(blockedBy[free] == .some(nil))

        let unblocked = try session.call(name: "list_features", arguments: ["unblocked": true, "status": "ready"])
        #expect(unblocked.hasPrefix("Unblocked features in project Alpha:"))
        #expect(try jsonRows(unblocked).map { $0["id"] as? Int64 } == [free, cleared])
    }

    @Test func getFeatureListsBothDirections() throws {
        let a = try feature("A")
        let b = try feature("B")
        let c = try feature("C")
        try store.addDependency(featureId: b, blockedBy: a, author: "user")
        try store.addDependency(featureId: c, blockedBy: b, author: "user")

        let json = try jsonBody(try session.call(name: "get_feature", arguments: ["id": .int(b)]))
        let blockedBy = try #require(json["blocked_by"] as? [[String: Any]])
        #expect(blockedBy.map { $0["id"] as? Int64 } == [a])
        #expect(blockedBy.first?["status"] as? String == "ready")
        #expect(blockedBy.first?["title"] as? String == "A")
        #expect((json["blocks"] as? [[String: Any]])?.map { $0["id"] as? Int64 } == [c])

        let alone = try jsonBody(try session.call(name: "get_feature", arguments: ["id": .int(a)]))
        #expect(alone["blocked_by"] == nil, "omitted when empty")
    }
}
