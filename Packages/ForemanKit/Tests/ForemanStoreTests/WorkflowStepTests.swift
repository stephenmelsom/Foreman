import Foundation
import ForemanStore
import Testing

@Suite final class WorkflowStepTests {
    private var dirs: [URL] = []
    deinit { dirs.forEach { try? FileManager.default.removeItem(at: $0) } }

    private let review = WorkflowStep(command: "/code-review", args: "high")
    private let simplify = WorkflowStep(command: "/simplify")
    private let plan = WorkflowStep(command: "/plan", stage: .beforeStart)
    private let retest = WorkflowStep(command: "/verify", stage: .afterFeedback)

    private func makeFeature(
        _ steps: [WorkflowStep], enforce: Bool, kind: DoneKind = .manual, bare: Bool = false
    ) throws -> (FeatureStore, Project, Feature) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-steps-\(UUID().uuidString)")
        dirs.append(dir)
        let store = try FeatureStore(path: dir.appendingPathComponent("foreman.db").path)
        let project = try store.addProject(Project(
            name: "P", repoPath: dir.path, doneKind: kind, workflowSteps: steps, enforceSteps: enforce,
            disableSlashCommands: bare))
        let feature = try store.createFeature(projectId: project.id!, title: "F", status: .inProgress)
        return (store, project, feature)
    }

    private func move(_ store: FeatureStore, _ id: Int64, to status: FeatureStatus) throws {
        try store.updateFeature(id: id, FeatureChange(status: status), author: "claude")
    }

    private func log(_ store: FeatureStore, _ id: Int64, _ body: String, kind: NoteKind = .progress) throws {
        try store.addNote(featureId: id, author: "claude", kind: kind, body: body)
    }

    private func violation(_ body: () throws -> Void) -> DoneContractViolation? {
        do {
            try body()
            return nil
        } catch {
            return error as? DoneContractViolation
        }
    }

    @Test func reviewIsRefusedUntilEveryBeforeReviewStepIsLogged() throws {
        let (store, _, feature) = try makeFeature([plan, review, simplify, retest], enforce: true)
        let id = feature.id!
        let refused = violation { try move(store, id, to: .review) }
        #expect(refused == .missingSteps(["/code-review high", "/simplify"], status: .review))
        #expect(refused?.errorDescription?.contains("/code-review high, /simplify") == true)
        #expect(try store.feature(id: id)?.status == .inProgress)

        try log(store, id, "Step done: /code-review high")
        try log(store, id, "Step done: /simplify", kind: .note)  // only progress notes count
        #expect(violation { try move(store, id, to: .review) } == .missingSteps(["/simplify"], status: .review))

        try log(store, id, "Tidied up.\nStep done: `/simplify` (nothing to change)")
        try move(store, id, to: .review)
        #expect(try store.feature(id: id)?.status == .review)
        #expect(try store.detail(featureId: id)?.workflow.map(\.done) == [false, true, true, false])
    }

    @Test func withoutEnforcementReviewSucceeds() throws {
        let (store, _, feature) = try makeFeature([review], enforce: false)
        try move(store, feature.id!, to: .review)
        #expect(try store.feature(id: feature.id!)?.status == .review)
    }

    @Test func skippingReviewIsCheckedOnlyWithoutPullRequests() throws {
        let (store, _, feature) = try makeFeature([simplify], enforce: true, kind: .manual)
        #expect(violation { try move(store, feature.id!, to: .done) } == .missingSteps(["/simplify"], status: .done))

        // A merged PR always reaches done.
        let (prStore, _, merged) = try makeFeature([simplify], enforce: true, kind: .pr)
        try prStore.updateFeature(
            id: merged.id!, FeatureChange(status: .done, prUrl: "https://example.com/pull/1", prState: .merged),
            author: "foreman")
        #expect(try prStore.feature(id: merged.id!)?.status == .done)
    }

    @Test func featureOverridesSkipAndAddSteps() throws {
        let (store, project, feature) = try makeFeature([review, simplify], enforce: true)
        var overrides = StepOverrides()
        overrides.remove(review, projectSteps: project.workflowSteps)
        overrides.add(WorkflowStep(command: "security-review"), projectSteps: project.workflowSteps)
        try store.updateFeature(id: feature.id!, FeatureChange(stepOverrides: overrides), author: "user")
        #expect(violation { try move(store, feature.id!, to: .review) }
            == .missingSteps(["/simplify", "/security-review"], status: .review))

        // Adding a skipped project step restores it, and no overrides are stored once there are none.
        overrides.add(review, projectSteps: project.workflowSteps)
        overrides.remove(WorkflowStep(command: "/security-review"), projectSteps: project.workflowSteps)
        try store.updateFeature(id: feature.id!, FeatureChange(stepOverrides: overrides), author: "user")
        #expect(try store.feature(id: feature.id!)?.stepOverrides == nil)
    }

    @Test func aBareProjectHasNoSteps() throws {
        let (store, _, feature) = try makeFeature([review], enforce: true, bare: true)
        #expect(try store.detail(featureId: feature.id!)?.contract.steps == [])
        try move(store, feature.id!, to: .review)
    }

    @Test func afterFeedbackStepsCountOnlyNotesSinceTheSendBack() throws {
        let (store, _, feature) = try makeFeature([retest], enforce: false)
        let id = feature.id!
        func done() throws -> Bool? { try store.detail(featureId: id)?.workflow.first?.done }
        try log(store, id, "Step done: /verify")
        #expect(try done() == false)
        try move(store, id, to: .review)
        try move(store, id, to: .inProgress)
        #expect(try done() == false)
        try log(store, id, "Step done: /verify")
        #expect(try done() == true)
    }

    @Test func aLogNamesExactlyThatStep() throws {
        let (store, _, feature) = try makeFeature([review], enforce: true)
        for other in ["Step done: /code-review", "Step done: /code-review high --fix", "Step done: /code-review highest",
                      "Will log Step done: /code-review high later"] {
            try log(store, feature.id!, other)
        }
        #expect(violation { try move(store, feature.id!, to: .review) } != nil)
        try log(store, feature.id!, "- **Step done:** /code-review high — 2 findings fixed.")
        try move(store, feature.id!, to: .review)
    }

    @Test func stepsAreNormalisedWhenSaved() throws {
        let (store, project, _) = try makeFeature(
            [
                WorkflowStep(command: " //code-review  high ", args: "--fix\n"),
                WorkflowStep(command: "  "),
                WorkflowStep(command: "simplify"),
                WorkflowStep(command: "/simplify"),
            ], enforce: false)
        #expect(try store.project(id: project.id!)?.workflowSteps.map(\.label)
            == ["/code-review high --fix", "/simplify"])
    }
}
