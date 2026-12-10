import Foundation
import ForemanStore
import Testing
@testable import ForemanMCPCore

@Suite struct WorkflowToolTests {
    @Test func briefingAndGetFeatureListStepsAndReviewNeedsThem() throws {
        let temp = try TempStore()
        let path = try temp.makeDir("a")
        let project = try temp.store.addProject(Project(
            name: "Alpha", repoPath: path, doneKind: .manual,
            workflowSteps: [WorkflowStep(command: "/simplify")], enforceSteps: true))
        let id = try temp.store.createFeature(projectId: project.id!, title: "F", status: .inProgress).id!
        let session = temp.session(env: ["FOREMAN_FEATURE_ID": "\(id)"], cwd: path, repos: [path: []])

        func steps() throws -> String? {
            try jsonBody(try session.call(name: "get_feature"))["workflow_steps"] as? String
        }
        #expect(try session.contextMarkdown()?.contains("## Workflow steps:") == true)
        #expect(try session.contextMarkdown()?.contains("- [ ] /simplify") == true)
        #expect(try steps()?.contains("- [ ] /simplify") == true)

        #expect(errorMessage { try session.call(name: "update_feature", arguments: ["status": "review"]) }?
            .contains("Workflow steps not logged yet: /simplify.") == true)
        _ = try session.call(name: "add_note", arguments: ["kind": "progress", "body": "Step done: /simplify"])
        #expect(try steps()?.contains("- [x] /simplify") == true)
        _ = try session.call(name: "update_feature", arguments: ["status": "review"])
    }
}
