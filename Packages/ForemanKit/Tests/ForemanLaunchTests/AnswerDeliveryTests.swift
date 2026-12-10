import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

@MainActor
@Suite struct AnswerDeliveryTests {
    let temp: TempStore
    let launcher = FakeLauncher()
    let coordinator: ExecutionCoordinator

    init() throws {
        temp = try TempStore()
        coordinator = ExecutionCoordinator(store: temp.store, launcher: launcher, prChecker: FakePRChecker())
        coordinator.trustCheck = { _ in true }
    }

    var store: FeatureStore { temp.store }

    /// A feature (executed, unless `execute` is false) with an unanswered question.
    func asking(execute: Bool = true) async throws -> (feature: Int64, question: Int64) {
        let project = try store.addProject(Project(name: "p", repoPath: temp.dir.appendingPathComponent("p").path))
        let feature = try store.createFeature(projectId: project.id!, title: "F", status: .ready).id!
        await launcher.useTmuxIds()
        if execute { try await coordinator.execute(featureId: feature) }
        let question = try store.addNote(
            featureId: feature, author: "claude:abc", kind: .question, body: "Tabs or spaces?\nMore detail.")
        return (feature, question.id!)
    }

    @Test func anAnswerIsSavedAndTypedIntoTheLiveSession() async throws {
        let (f, q) = try await asking()

        let delivery = try await coordinator.answer(questionId: q, featureId: f, text: "Spaces")

        #expect(delivery == .sent)
        let sent = await launcher.sent
        #expect(sent.map(\.text) == ["Answer to your question on Foreman feature #\(f) (\"Tabs or spaces?\"): Spaces"])
        #expect(sent.map(\.terminalId) == ["foreman-1"])
        let reply = try #require(try store.notes(featureId: f).last)
        #expect(reply.author == "user")
        #expect(reply.body == "Spaces")
        #expect(reply.replyTo == q)
        #expect(try store.openQuestions().isEmpty)
    }

    @Test func aSecondAnswerIsRefusedAndNotTyped() async throws {
        let (f, q) = try await asking()
        try await coordinator.answer(questionId: q, featureId: f, text: "Spaces")
        await #expect(throws: StoreError.alreadyAnswered(q)) {
            try await coordinator.answer(questionId: q, featureId: f, text: "Tabs")
        }
        let count = await launcher.sent.count
        #expect(count == 1)
    }

    @Test func withoutALiveSessionTheAnswerIsOnlySaved() async throws {
        let (f, q) = try await asking()
        await launcher.close("foreman-1")

        let delivery = try await coordinator.answer(questionId: q, featureId: f, text: "Spaces")

        #expect(delivery == .noSession)
        let sent = await launcher.sent
        #expect(sent.isEmpty)
        #expect(try store.notes(featureId: f).last?.replyTo == q)
    }

    @Test func aFeatureThatNeverRanHasNoSession() async throws {
        let (f, q) = try await asking(execute: false)
        let delivery = try await coordinator.answer(questionId: q, featureId: f, text: "Spaces")
        #expect(delivery == .noSession)
        let sent = await launcher.sent
        #expect(sent.isEmpty)
    }

    @Test func aSendFailureIsReportedAndTheAnswerKept() async throws {
        let (f, q) = try await asking()
        let error = LaunchError.unsupported("Sending text to a session")
        await launcher.setSendFailure(error)

        let delivery = try await coordinator.answer(questionId: q, featureId: f, text: "Spaces")

        #expect(delivery == .failed(reason: error.localizedDescription))
        #expect(try store.notes(featureId: f).last?.body == "Spaces")
    }

    @Test func theTypedMessageCarriesNoControlKeys() {
        let message = ExecutionCoordinator.answerMessage(
            featureId: 3, question: String(repeating: "q", count: 200), answer: "/exit\u{1b}[201~\u{3}\r\nsecond\tline")
        let excerpt = String(repeating: "q", count: 120)
        #expect(message.hasPrefix("Answer to your question on Foreman feature #3 (\"\(excerpt)…\"): "))
        #expect(message.hasSuffix("/exit[201~\nsecond\tline"))
    }
}
