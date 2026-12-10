import AppKit
import ForemanLaunch
import ForemanStore
import Foundation
import Testing
@testable import Foreman

@MainActor
@Suite struct MenuBarTests {
    @Test func summaryListsRunningNeedsYouAndReview() throws {
        let temp = try TempModel()
        let model = temp.model
        let project = try temp.addProject("p")
        let store = temp.store
        let running = try store.createFeature(projectId: project, title: "running", status: .inProgress)
        let stalled = try store.createFeature(projectId: project, title: "stalled", status: .inProgress)
        let asking = try store.createFeature(projectId: project, title: "asking", status: .inProgress)
        let review = try store.createFeature(projectId: project, title: "review", status: .review)
        for feature in [stalled, asking] {
            try store.addRun(Run(featureId: feature.key, sessionId: UUID().uuidString, workingDirectory: temp.dir.path))
        }
        try store.addNote(featureId: asking.key, author: "claude", kind: .question, body: "Which one?")
        model.simulatedLiveIds = [running.key]
        model.reload()

        let summary = MenuBarSummary(model: model)
        #expect(summary.running.map(\.key) == [running.key])
        #expect(summary.needsYou.map(\.id) == [asking.key, stalled.key], "questions first, each feature once")
        #expect(summary.needsYou.map(\.need) == [.question("Which one?"), .stalled])
        #expect(summary.review.map(\.key) == [review.key])
        #expect(summary.queuedCount == 0)

        model.addNote(featureId: asking.key, body: "That one")
        let answered = MenuBarSummary(model: model).needsYou
        #expect(Set(answered.map(\.id)) == [asking.key, stalled.key])
        #expect(answered.map(\.need) == [.stalled, .stalled], "answered, so only stalled")
    }

    @Test func anotherConnectionsQuestionReachesTheMenu() async throws {
        let temp = try TempModel(watchChanges: true)
        let model = temp.model
        let project = try temp.addProject("p")
        let feature = try temp.store.createFeature(projectId: project, title: "f", status: .inProgress)
        model.reload()
        model.start()
        defer { model.stop() }
        // Let the watcher take its first data_version before the other connection writes.
        try await Task.sleep(for: .milliseconds(200))

        let other = try FeatureStore(path: temp.path)
        try other.addNote(featureId: feature.key, author: "claude", kind: .question, body: "?")
        for _ in 0..<60 where model.openQuestions.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(MenuBarSummary(model: model).needsYou.map(\.id) == [feature.key])
    }

    @Test func focusGoesToTheSessionsTerminalAndAFailureAsksForTheWindow() async throws {
        let launcher = FakeLauncher()
        let temp = try TempModel(launcher: launcher)
        let model = temp.model
        let project = try temp.addProject("p")
        let open = try temp.store.createFeature(projectId: project, title: "open", status: .inProgress)
        let none = try temp.store.createFeature(projectId: project, title: "no session", status: .inProgress)
        try temp.store.addRun(Run(
            featureId: open.key, sessionId: UUID().uuidString, workingDirectory: temp.dir.path,
            ghosttyTerminalId: "terminal-1"))
        model.reload()

        var failures = 0
        model.focus(featureId: open.key) { failures += 1 }
        for _ in 0..<100 where launcher.focusedIds.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(launcher.focusedIds == ["terminal-1"])
        #expect(failures == 0)

        model.focus(featureId: none.key) { failures += 1 }
        for _ in 0..<100 where failures == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(failures == 1)
        #expect(model.errorMessage != nil)
    }

    @Test func closingTheWindowKeepsRunningOnlyWithAnEnabledMenuBarItem() throws {
        let suite = "foreman-menubar-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let delegate = AppDelegate()
        delegate.defaults = defaults

        #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(.shared), "no menu bar item yet")
        delegate.hasMenuBarExtra = true
        #expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(.shared), "enabled by default")
        defaults.set(false, forKey: MenuBarSettings.enabledKey)
        #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(.shared))
    }

    @Test func menuTextIsOneShortLineAndOnlyWebLinksOpen() {
        var feature = Feature(id: 7, projectId: 1, title: String(repeating: "a", count: 80))
        #expect(MenuBarSummary.title(feature, limit: 10) == "#7 aaaaaaaaa…")
        #expect(MenuBarSummary.shortened("first\nsecond", limit: 20) == "first")
        #expect(MenuBarSummary.pullRequestURL(feature) == nil)
        feature.prUrl = "file:///etc/passwd"
        #expect(MenuBarSummary.pullRequestURL(feature) == nil)
        feature.prUrl = " https://github.com/o/r/pull/1 "
        #expect(MenuBarSummary.pullRequestURL(feature)?.absoluteString == "https://github.com/o/r/pull/1")
    }
}
