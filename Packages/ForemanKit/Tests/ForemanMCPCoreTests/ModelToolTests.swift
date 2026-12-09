import Foundation
import Testing
@testable import ForemanMCPCore
import ForemanStore

@Suite struct SessionSettingsToolTests {
    @Test func createUpdateAndGetFeatureCarryModelAndEffort() throws {
        let temp = try TempStore()
        let aPath = try temp.makeDir("a")
        var project = try temp.store.addProject(Project(name: "Alpha", repoPath: aPath))
        project.model = "haiku"
        project.effort = .low
        try temp.store.updateProject(project)
        let session = temp.session(cwd: aPath, repos: [aPath: []])

        let out = try session.call(
            name: "create_feature", arguments: ["title": "Fast", "model": " opus ", "effort": "High"])
        let created = try jsonBody(out)
        #expect(created["model"] as? String == "opus")
        #expect(created["effort"] as? String == "high")
        let id = try #require(try temp.store.features(projectId: project.id!).first?.id)
        #expect(try temp.store.feature(id: id)?.sessionSettings == SessionSettings(model: "opus", effort: .high))
        try temp.store.addRun(
            Run(featureId: id, sessionId: "abc", workingDirectory: "/tmp", model: "opus", effort: .high))

        let detail = try jsonBody(try session.call(name: "get_feature", arguments: ["id": .int(id)]))
        let feature = try #require(detail["feature"] as? [String: Any])
        #expect(feature["model"] as? String == "opus")
        #expect(feature["effort"] as? String == "high")
        let projectInfo = try #require(detail["project"] as? [String: Any])
        #expect(projectInfo["model"] as? String == "haiku")
        #expect(projectInfo["effort"] as? String == "low")
        let run = try #require((detail["runs"] as? [[String: Any]])?.first)
        #expect(run["model"] as? String == "opus")
        #expect(run["effort"] as? String == "high")

        // update_feature with only a model or effort is a valid update; empty clears them.
        let updated = try jsonBody(try session.call(
            name: "update_feature", arguments: ["id": .int(id), "model": "claude-sonnet-5-5", "effort": "max"]))
        #expect(updated["model"] as? String == "claude-sonnet-5-5")
        #expect(updated["effort"] as? String == "max")
        _ = try session.call(name: "update_feature", arguments: ["id": .int(id), "model": ""])
        #expect(try temp.store.feature(id: id)?.sessionSettings == SessionSettings(effort: .max))
        _ = try session.call(name: "update_feature", arguments: ["id": .int(id), "effort": ""])
        #expect(try temp.store.feature(id: id)?.sessionSettings == SessionSettings.none)
        let cleared = try #require(
            try jsonBody(try session.call(name: "get_feature", arguments: ["id": .int(id)]))["feature"] as? [String: Any])
        #expect(cleared["model"] == nil)
        #expect(cleared["effort"] == nil)

        #expect(errorMessage { try session.call(name: "update_feature", arguments: ["id": .int(id), "model": 3]) }
            == "`model` must be a string, not a number.")
        #expect(errorMessage { try session.call(name: "update_feature", arguments: ["id": .int(id), "effort": "turbo"]) }
            == "`effort`: Unknown effort \"turbo\". Valid efforts: low, medium, high, xhigh, max.")
        #expect(errorMessage { try session.call(name: "create_feature", arguments: ["title": "x", "effort": "fast"]) }?
            .contains("Valid efforts") == true)
    }

    @Test func updateProjectSetsAndClearsModelAndEffort() throws {
        let temp = try TempStore()
        let repo = try temp.makeDir("r")
        let session = temp.session(cwd: repo, repos: [repo: []])
        _ = try session.call(name: "add_project")

        let out = try session.call(name: "update_project", arguments: ["model": " sonnet ", "effort": "xhigh"])
        #expect(out.contains("(model, effort)"))
        #expect(!out.contains("Note:"))
        let settings = try jsonBody(try session.call(name: "get_project"))
        #expect(settings["model"] as? String == "sonnet")
        #expect(settings["effort"] as? String == "xhigh")

        let warned = try session.call(name: "update_project", arguments: ["extra_claude_args": "--model opus --effort low"])
        #expect(warned.contains("Note: extra_claude_args has --model and --effort"))

        _ = try session.call(name: "update_project", arguments: ["model": "", "effort": ""])
        #expect(try temp.store.project(repoPath: repo)?.sessionSettings == SessionSettings.none)
        let cleared = try jsonBody(try session.call(name: "get_project"))
        #expect(cleared["model"] == nil)
        #expect(cleared["effort"] == nil)
        #expect(errorMessage { try session.call(name: "update_project", arguments: ["effort": "turbo"]) }?
            .contains("Valid efforts") == true)
    }
}
