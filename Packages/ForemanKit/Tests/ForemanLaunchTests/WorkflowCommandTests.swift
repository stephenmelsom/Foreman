import Foundation
import ForemanStore
import Testing
@testable import ForemanLaunch

@Suite struct WorkflowCommandTests {
    private let session = UUID()

    private func project(bare: Bool = false, steps: [WorkflowStep] = []) -> Project {
        Project(id: 1, name: "P", repoPath: "/tmp/p", workflowSteps: steps, disableSlashCommands: bare)
    }

    private let feature = Feature(id: 7, projectId: 1, title: "F")

    private func start(_ project: Project) -> String {
        ClaudeCommand.start(feature: feature, project: project, sessionId: session, databasePath: "/tmp/db")
            .commandLine
    }

    @Test func disablingSkillsAddsTheFlagToStartAndResume() {
        #expect(!start(project()).contains("--disable-slash-commands"))
        #expect(start(project(bare: true)).contains(" --disable-slash-commands --dangerously-skip-permissions "))
        let run = Run(featureId: 7, sessionId: "abc", workingDirectory: "/tmp/p")
        let resumed = ClaudeCommand.resume(
            run: run, feature: feature, project: project(bare: true), databasePath: "/tmp/db")
        #expect(resumed.commandLine.contains(" --disable-slash-commands --dangerously-skip-permissions --resume abc"))
    }

    @Test func promptsListTheStepsOfTheirStages() {
        let steps = [
            WorkflowStep(command: "/plan", stage: .beforeStart),
            WorkflowStep(command: "/code-review", args: "high"),
            WorkflowStep(command: "/verify", stage: .afterFeedback),
        ]
        let first = ClaudeCommand.prompt(feature: feature, project: project(steps: steps))
        #expect(first.contains("Workflow steps before starting: /plan."))
        #expect(first.contains("Workflow steps before review: /code-review high."))
        #expect(first.contains("Step done:"))
        #expect(!first.contains("/verify"))
        let back = ClaudeCommand.sendBackPrompt(feature: feature, project: project(steps: steps), note: "fix it")
        #expect(back.contains("Workflow steps after review feedback: /verify."))
        #expect(!back.contains("/code-review"))
        #expect(!ClaudeCommand.prompt(feature: feature, project: project()).contains("Workflow steps"))
        #expect(!ClaudeCommand.prompt(feature: feature, project: project(bare: true, steps: steps))
            .contains("Workflow steps"))
    }
}
