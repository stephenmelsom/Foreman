import ForemanStore
import Foundation
import Testing
@testable import Foreman

@MainActor
@Suite struct QuestionAppTests {
    let defaults = TempDefaults()
    let notifier = RecordingNotifier()
    let launcher = FakeLauncher()
    let temp: TempModel

    init() throws {
        temp = try TempModel(launcher: launcher, notifier: notifier, defaults: defaults.defaults)
    }

    var model: AppModel { temp.model }
    var store: FeatureStore { temp.store }

    func asking(_ title: String, in project: Int64) throws -> (feature: Int64, question: Int64) {
        let feature = try store.createFeature(projectId: project, title: title, status: .inProgress).key
        let question = try store.addNote(featureId: feature, author: "claude:abc", kind: .question, body: "Which?")
        return (feature, question.id!)
    }

    func relaunch(notifier: RecordingNotifier, defaults: UserDefaults) throws -> AppModel {
        try AppModel(
            storePath: temp.path, launcher: FakeLauncher(), prChecker: FakePRStatusChecker(),
            configuration: .testing, notifier: notifier, notificationDefaults: defaults)
    }

    @Test func needsYouListsFeaturesUntilTheyAreAnswered() throws {
        let p = try temp.addProject("repo")
        let asked = try asking("Asking", in: p)
        _ = try store.createFeature(projectId: p, title: "Quiet", status: .inProgress)
        model.reload()
        model.sidebarSelection = .needsYou

        #expect(model.needsYouCount == 1)
        #expect(model.visibleFeatures.map(\.key) == [asked.feature])

        model.markAnswered(questionId: asked.question)
        #expect(model.needsYouCount == 0)
        #expect(model.visibleFeatures.isEmpty)
    }

    @Test func eachQuestionNotifiesOnce() throws {
        let p = try temp.addProject("repo")
        let first = try asking("Dark mode", in: p)
        model.reload()
        model.reload()
        #expect(notifier.posted == [
            FeatureNotification(
                kind: .question, featureId: first.feature, subtitle: "repo",
                body: "#\(first.feature) Dark mode: Which?")
        ])

        try store.addNote(featureId: first.feature, author: "claude", kind: .question, body: "And this?")
        model.reload()
        model.reload()
        #expect(notifier.kinds == [.question, .question])

        // A relaunch repeats nothing, but announces what arrived while the app was closed.
        let later = try asking("Later", in: p)
        let next = RecordingNotifier()
        let relaunched = try relaunch(notifier: next, defaults: defaults.defaults)
        relaunched.reload()
        #expect(next.posted.map(\.featureId) == [later.feature])
    }

    @Test func questionsAlreadyThereAtTheFirstLaunchAreNotAnnounced() throws {
        let p = try temp.addProject("repo")
        _ = try asking("Old", in: p)
        let fresh = TempDefaults()
        let first = RecordingNotifier()
        let launched = try relaunch(notifier: first, defaults: fresh.defaults)
        #expect(first.posted.isEmpty)
        #expect(launched.needsYouCount == 1)
    }

    @Test func answeringTypesIntoTheSessionAndClearsNeedsYou() async throws {
        model.simulatedLiveIds = nil
        let p = try temp.addProject("repo")
        let f = try store.createFeature(projectId: p, title: "Thing", status: .ready).key
        model.reload()
        try await model.coordinator.execute(featureId: f)
        let q = try store.addNote(featureId: f, author: "claude", kind: .question, body: "Which?").id!
        model.reload()

        await model.answer(questionId: q, featureId: f, text: "  This one  ")?.value

        #expect(launcher.sentTexts == ["Answer to your question on Foreman feature #\(f) (\"Which?\"): This one"])
        #expect(model.needsYouCount == 0)
        #expect(model.errorMessage == nil)
    }

    @Test func anUndeliverableAnswerSaysSo() async throws {
        let p = try temp.addProject("repo")
        let asked = try asking("Not running", in: p)
        model.reload()

        await model.answer(questionId: asked.question, featureId: asked.feature, text: "Yes")?.value

        #expect(model.errorMessage?.contains("no session is running") == true)
        #expect(model.needsYouCount == 0)
        #expect(launcher.sentTexts.isEmpty)
    }
}
