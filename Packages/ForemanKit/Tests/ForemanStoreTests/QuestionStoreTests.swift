import Foundation
import ForemanStore
import Testing

@Suite final class QuestionStoreTests {
    let dir: URL
    let store: FeatureStore
    let project: Int64

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-questions-\(UUID().uuidString)")
        store = try FeatureStore(path: dir.appendingPathComponent("foreman.db").path)
        project = try store.addProject(Project(name: "p", repoPath: dir.appendingPathComponent("p").path)).id!
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func feature(_ status: FeatureStatus = .inProgress) throws -> Int64 {
        try store.createFeature(projectId: project, title: "F", status: status).id!
    }

    func ask(_ feature: Int64, _ body: String) throws -> Int64 {
        try store.addNote(featureId: feature, author: "claude:abc", kind: .question, body: body).id!
    }

    @Test func aQuestionIsOpenUntilItIsAnswered() throws {
        let f = try feature()
        let other = try feature()
        try store.addNote(featureId: other, author: "claude", kind: .progress, body: "no question here")
        #expect(try store.openQuestions().isEmpty)

        let q = try ask(f, "Which?")
        // A session's own note after it is not a reply.
        try store.addNote(featureId: f, author: "claude:abc", body: "carrying on")
        #expect(try store.openQuestions().mapValues(\.id) == [f: q])

        let reply = try store.answerQuestion(noteId: q, author: "user", body: "The first")
        #expect(reply.replyTo == q)
        #expect(reply.featureId == f)
        #expect(try store.notes(featureId: f).last?.replyTo == q)
        #expect(try store.openQuestions().isEmpty)
        #expect(try store.unansweredQuestions(after: 0).isEmpty)
    }

    @Test func onlyTheLatestQuestionCounts() throws {
        let f = try feature()
        let first = try ask(f, "One?")
        let second = try ask(f, "Two?")
        #expect(try store.openQuestions()[f]?.id == second)
        #expect(try store.unansweredQuestions(after: 0).map(\.id) == [first, second])
        #expect(try store.unansweredQuestions(after: first).map(\.id) == [second])

        // Answering the older one leaves the newer waiting.
        try store.answerQuestion(noteId: first, author: "user", body: "a")
        #expect(try store.openQuestions()[f]?.id == second)
        try store.answerQuestion(noteId: second, author: "user", body: "b")
        #expect(try store.openQuestions().isEmpty)
    }

    @Test func answeringTheLatestQuestionClearsTheFeature() throws {
        let f = try feature()
        _ = try ask(f, "One?")
        let second = try ask(f, "Two?")
        try store.answerQuestion(noteId: second, author: "user", body: "b")
        #expect(try store.openQuestions().isEmpty)
    }

    @Test func closedFeaturesDoNotWait() throws {
        for status in [FeatureStatus.done, .dropped] {
            _ = try ask(try feature(status), "Still there?")
        }
        let review = try feature(.review)
        _ = try ask(review, "Merge it?")
        #expect(try Array(store.openQuestions().keys) == [review])
        #expect(try store.unansweredQuestions(after: 0).map(\.featureId) == [review])
    }

    @Test func onlyAQuestionCanBeAnsweredAndOnlyOnce() throws {
        let f = try feature()
        let plain = try store.addNote(featureId: f, author: "user", body: "x").id!
        #expect(throws: StoreError.noSuchQuestion(plain)) {
            try store.answerQuestion(noteId: plain, author: "user", body: "y")
        }
        let q = try ask(f, "?")
        try store.answerQuestion(noteId: q, author: "user", body: "y")
        #expect(throws: StoreError.alreadyAnswered(q)) {
            try store.answerQuestion(noteId: q, author: "user", body: "z")
        }
        let last = try store.notes(featureId: f).last?.id
        #expect(try store.lastNoteId() == last)
    }
}
