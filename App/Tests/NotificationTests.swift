import ForemanLaunch
import ForemanStore
import Foundation
import Testing
@testable import Foreman

/// Records what would have been posted.
@MainActor
final class RecordingNotifier: FeatureNotifier {
    var onOpen: ((Int64) -> Void)?
    private(set) var posted: [FeatureNotification] = []
    private(set) var authorizationRequests = 0

    func requestAuthorization() { authorizationRequests += 1 }
    func post(_ notification: FeatureNotification) { posted.append(notification) }

    var kinds: [NotificationKind] { posted.map(\.kind) }
}

/// A private `UserDefaults` suite, removed when the value goes away.
final class TempDefaults {
    let name = "foreman-notification-tests-\(UUID().uuidString)"
    let defaults: UserDefaults

    init() { defaults = UserDefaults(suiteName: name)! }

    deinit { defaults.removePersistentDomain(forName: name) }
}

@MainActor
@Suite struct NotificationTests {
    let defaults = TempDefaults()
    let notifier = RecordingNotifier()
    let temp: TempModel

    init() throws {
        temp = try TempModel(notifier: notifier, defaults: defaults.defaults)
    }

    var model: AppModel { temp.model }
    var store: FeatureStore { temp.store }

    /// A feature in review with a PR, moved there by a session.
    func reviewing(_ project: Int64, _ title: String, pr: String) throws -> Int64 {
        let id = try store.createFeature(projectId: project, title: title, status: .inProgress).key
        try store.updateFeature(id: id, FeatureChange(status: .review, prUrl: pr), author: "claude:abc")
        return id
    }

    /// Another app launch on the same database and settings.
    func relaunch(notifier: RecordingNotifier, defaults: UserDefaults? = nil) throws -> AppModel {
        let model = try AppModel(
            storePath: temp.path, launcher: FakeLauncher(), prChecker: FakePRStatusChecker(),
            configuration: .testing, notifier: notifier, notificationDefaults: defaults ?? self.defaults.defaults)
        model.simulatedLiveIds = []
        return model
    }

    // MARK: - Feature changes

    @Test func reachingReviewNotifiesOnce() throws {
        let p = try temp.addProject("repo")
        let f = try store.createFeature(projectId: p, title: "Dark mode", status: .inProgress).key
        model.reload()
        #expect(notifier.posted.isEmpty)

        try store.updateFeature(id: f, FeatureChange(status: .review, prUrl: "https://x/pull/1"), author: "claude:abc")
        model.reload()
        model.reload()
        #expect(notifier.posted == [
            FeatureNotification(kind: .review, featureId: f, subtitle: "repo", body: "#\(f) Dark mode")
        ])
        #expect(notifier.posted[0].title == "Ready for Review")
    }

    @Test func oldStateIsNotAnnouncedOnFirstLaunchOrRelaunch() throws {
        let p = try temp.addProject("repo")
        _ = try reviewing(p, "Already in review", pr: "https://x/pull/1")
        let merged = try reviewing(p, "Merged", pr: "https://x/pull/2")
        try store.updateFeature(id: merged, FeatureChange(status: .done, prState: .merged), author: "foreman")

        // The very first launch (nothing saved) records a baseline without notifying.
        let fresh = TempDefaults()
        let first = RecordingNotifier()
        let launched = try relaunch(notifier: first, defaults: fresh.defaults)
        launched.reload()
        #expect(first.posted.isEmpty)
        #expect(fresh.defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("notify.lastSeen.") })

        // Later launches don't repeat what was already seen.
        let second = RecordingNotifier()
        let again = try relaunch(notifier: second, defaults: fresh.defaults)
        again.reload()
        #expect(second.posted.isEmpty)
    }

    @Test func aChangeWhileTheAppWasClosedIsAnnouncedAtTheNextLaunchOnly() throws {
        let p = try temp.addProject("repo")
        let f = try store.createFeature(projectId: p, title: "Thing", status: .inProgress).key
        model.reload()

        // The app quits; a session moves the feature to review meanwhile.
        try store.updateFeature(id: f, FeatureChange(status: .review, prUrl: "https://x/pull/1"), author: "claude:abc")
        let next = RecordingNotifier()
        let relaunched = try relaunch(notifier: next)
        #expect(next.kinds == [.review])

        relaunched.reload()
        let later = RecordingNotifier()
        _ = try relaunch(notifier: later)
        #expect(next.kinds == [.review])
        #expect(later.posted.isEmpty)
    }

    @Test func aMoveToReviewByTheUserIsNotAnnounced() throws {
        let p = try temp.addProject("repo", doneKind: .manual)
        let f = try store.createFeature(projectId: p, title: "Thing", status: .inProgress).key
        model.reload()
        model.setStatus(featureId: f, to: .review)
        #expect(model.feature(id: f)?.status == .review)
        #expect(notifier.posted.isEmpty)
    }

    @Test func mergedAndClosedPullRequestsNotify() throws {
        let p = try temp.addProject("repo")
        let merged = try reviewing(p, "Merged one", pr: "https://x/pull/1")
        let closed = try reviewing(p, "Closed one", pr: "https://x/pull/2")
        model.reload()
        #expect(notifier.posted.isEmpty, "features first seen in review are a baseline")

        try store.updateFeature(
            id: merged, FeatureChange(status: .done, prState: .merged, statusNote: "pull request merged"),
            author: "foreman")
        try store.updateFeature(id: closed, FeatureChange(prState: .closed), author: "foreman")
        model.reload()
        let latest = notifier.posted
        #expect(latest.map(\.kind).sorted { $0.rawValue < $1.rawValue } == [.merged, .prClosed])
        #expect(latest.first { $0.kind == .merged }?.featureId == merged)
        let closedNote = try #require(latest.first { $0.kind == .prClosed })
        #expect(closedNote.featureId == closed)
        #expect(closedNote.body == "#\(closed) Closed one was closed without merging.")

        model.reload()
        #expect(notifier.posted.count == 2)
    }

    /// What a PR refresh writes.
    func refresh(_ id: Int64, _ checks: PRCheckState?, _ review: PRReviewDecision? = nil) throws {
        try store.updateFeature(
            id: id, FeatureChange(prState: .open, prSignals: PRSignals(checks: checks, reviewDecision: review)),
            author: "foreman")
        model.reload()
    }

    @Test func failingChecksAndRequestedChangesNotifyOncePerTransition() throws {
        let p = try temp.addProject("repo")
        let f = try reviewing(p, "Dark mode", pr: "https://x/pull/1")
        model.reload()
        try refresh(f, .pending, .reviewRequired)
        #expect(notifier.posted.isEmpty)

        try refresh(f, .failing, .reviewRequired)
        model.reload()
        #expect(notifier.posted == [
            FeatureNotification(
                kind: .checksFailing, featureId: f, subtitle: "repo", body: "#\(f) Dark mode has failing CI checks.")
        ])

        try refresh(f, .failing, .changesRequested)
        model.reload()
        #expect(notifier.kinds == [.checksFailing, .changesRequested])
        #expect(notifier.posted[1].body == "A reviewer requested changes on #\(f) Dark mode.")

        // Another launch on the same state repeats nothing.
        let next = RecordingNotifier()
        _ = try relaunch(notifier: next)
        #expect(next.posted.isEmpty)

        // Fixed, then broken again: a new transition.
        try refresh(f, .passing, .approved)
        try refresh(f, .failing, .approved)
        #expect(notifier.kinds == [.checksFailing, .changesRequested, .checksFailing])
    }

    @Test func sendingBackForFailingChecksStillNotifies() throws {
        let p = try temp.addProject("repo")
        let f = try reviewing(p, "Thing", pr: "https://x/pull/1")
        model.reload()
        try store.updateFeature(
            id: f,
            FeatureChange(status: .inProgress, prState: .open, prSignals: PRSignals(checks: .failing)),
            author: "foreman")
        model.reload()
        #expect(notifier.kinds == [.checksFailing])
    }

    @Test func aClosedPullRequestDoesNotReportItsChecks() throws {
        let p = try temp.addProject("repo")
        let f = try reviewing(p, "Closed", pr: "https://x/pull/1")
        model.reload()
        try store.updateFeature(
            id: f,
            FeatureChange(prState: .closed, prSignals: PRSignals(checks: .failing, reviewDecision: .changesRequested)),
            author: "foreman")
        model.reload()
        #expect(notifier.kinds == [.prClosed])
    }

    @Test func checkAndReviewNotificationsHaveTheirOwnToggles() throws {
        let p = try temp.addProject("repo")
        let f = try reviewing(p, "One", pr: "https://x/pull/1")
        let g = try reviewing(p, "Two", pr: "https://x/pull/2")
        model.reload()

        defaults.defaults.set(false, forKey: NotificationKind.checksFailing.defaultsKey)
        try refresh(f, .failing, .changesRequested)
        #expect(notifier.kinds == [.changesRequested])

        defaults.defaults.set(true, forKey: NotificationKind.checksFailing.defaultsKey)
        defaults.defaults.set(false, forKey: NotificationKind.changesRequested.defaultsKey)
        try refresh(g, .failing, .changesRequested)
        #expect(notifier.kinds == [.changesRequested, .checksFailing])
        #expect(notifier.posted.last?.featureId == g)
    }

    @Test func stateSavedBeforeChecksWereTrackedStillDecodes() throws {
        let p = try temp.addProject("repo")
        let failing = try reviewing(p, "Already failing", pr: "https://x/pull/1")
        let working = try store.createFeature(projectId: p, title: "Working", status: .inProgress).key
        try store.updateFeature(
            id: failing,
            FeatureChange(prState: .open, prSignals: PRSignals(checks: .failing, reviewDecision: .changesRequested)),
            author: "foreman")
        let old = TempDefaults()
        let saved = #"{"\#(failing)":{"status":"review","prState":"open"},"\#(working)":{"status":"in_progress"}}"#
        old.defaults.set(Data(saved.utf8), forKey: "notify.lastSeen.\(temp.path)")
        try store.updateFeature(
            id: working, FeatureChange(status: .review, prUrl: "https://x/pull/2"), author: "claude:abc")

        // The move to review proves the old state was read; what the other PR already showed isn't news.
        let upgraded = RecordingNotifier()
        let launched = try relaunch(notifier: upgraded, defaults: old.defaults)
        launched.reload()
        #expect(upgraded.kinds == [.review])
        #expect(upgraded.posted.first?.featureId == working)
    }

    @Test func eachKindCanBeTurnedOff() throws {
        let p = try temp.addProject("repo")
        let f = try store.createFeature(projectId: p, title: "Thing", status: .inProgress).key
        let g = try store.createFeature(projectId: p, title: "Other", status: .inProgress).key
        model.reload()

        defaults.defaults.set(false, forKey: NotificationKind.review.defaultsKey)
        try store.updateFeature(id: f, FeatureChange(status: .review, prUrl: "https://x/pull/1"), author: "claude")
        model.reload()
        model.coordinator.onEvent?(.sessionEnded(featureId: g))
        #expect(notifier.kinds == [.sessionEnded])

        defaults.defaults.set(false, forKey: NotificationKind.sessionEnded.defaultsKey)
        model.coordinator.onEvent?(.sessionEnded(featureId: g))
        #expect(notifier.kinds == [.sessionEnded])

        // Turning review back on doesn't replay the change it missed.
        defaults.defaults.set(true, forKey: NotificationKind.review.defaultsKey)
        model.reload()
        #expect(notifier.kinds == [.sessionEnded])
        #expect(NotificationKind.allCases.allSatisfy { !$0.defaultsKey.isEmpty })
        #expect(NotificationKind.launchFailed.isEnabled(in: defaults.defaults), "kinds are on until turned off")
    }

    // MARK: - Coordinator events

    @Test func coordinatorEventsNotify() throws {
        let p = try temp.addProject("repo")
        let queued = try store.createFeature(projectId: p, title: "Queued", status: .inProgress).key
        let failed = try store.createFeature(projectId: p, title: "Broken", status: .ready).key
        let finished = try reviewing(p, "Finished", pr: "https://x/pull/1")
        model.reload()

        model.coordinator.onEvent?(.queuedFeatureStarted(featureId: queued))
        model.coordinator.onEvent?(.launchFailed(featureId: failed, reason: "Ghostty isn't installed."))
        model.coordinator.onEvent?(.sessionEnded(featureId: queued))
        model.coordinator.onEvent?(.sessionEnded(featureId: finished))
        model.coordinator.onEvent?(.sessionEnded(featureId: 9999))

        #expect(notifier.posted == [
            FeatureNotification(kind: .queuedStarted, featureId: queued, subtitle: "repo", body: "#\(queued) Queued"),
            FeatureNotification(
                kind: .launchFailed, featureId: failed, subtitle: "repo", body: "#\(failed) Broken: Ghostty isn't installed."),
            FeatureNotification(
                kind: .sessionEnded, featureId: queued, subtitle: "repo", body: "#\(queued) Queued: session ended while in progress."),
        ], "a session that ends after review, or of a deleted feature, says nothing")
    }

    @Test func aConflictSendBackNotifies() throws {
        let p = try temp.addProject("repo")
        let id = try store.createFeature(projectId: p, title: "Clash", status: .inProgress).key
        model.reload()

        model.coordinator.onEvent?(.conflictSentBack(featureId: id))
        #expect(notifier.posted == [
            FeatureNotification(
                kind: .mergeConflict, featureId: id, subtitle: "repo",
                body: "#\(id) Clash conflicts with its base branch: sent back to resolve them."),
        ])

        defaults.defaults.set(false, forKey: NotificationKind.mergeConflict.defaultsKey)
        model.coordinator.onEvent?(.conflictSentBack(featureId: id))
        #expect(notifier.posted.count == 1)
    }

    @Test func queuedStartAndSessionEndThroughTheRealCoordinator() async throws {
        let launcher = FakeLauncher()
        let temp = try TempModel(launcher: launcher, notifier: notifier, defaults: defaults.defaults)
        let model = temp.model
        model.simulatedLiveIds = nil
        let p = try temp.addProject("repo")
        var project = try #require(model.project(id: p))
        project.maxParallel = 1
        model.updateProject(project)
        let ids = try (1...2).map { try temp.store.createFeature(projectId: p, title: "F\($0)", status: .ready).key }
        model.reload()

        try await model.coordinator.execute(try model.coordinator.plan(featureIds: ids))
        await model.coordinator.refreshLiveness()
        #expect(notifier.posted.isEmpty)

        let run = try #require(try temp.store.runs(featureId: ids[0]).first)
        launcher.close(terminalId: try #require(run.ghosttyTerminalId))
        await model.coordinator.refreshLiveness()
        #expect(notifier.posted.map(\.kind) == [.sessionEnded, .queuedStarted])
        #expect(notifier.posted.map(\.featureId) == [ids[0], ids[1]])
    }

    @Test func aStalledRunNotifiesOnceAndItsClickSelectsTheFeature() async throws {
        let launcher = FakeLauncher()
        let temp = try TempModel(launcher: launcher, notifier: notifier, defaults: defaults.defaults)
        let model = temp.model
        model.simulatedLiveIds = nil
        let p = try temp.addProject("repo")
        let f = try temp.store.createFeature(projectId: p, title: "Dark mode", status: .ready).key
        model.reload()
        try await model.coordinator.execute(featureId: f)

        launcher.close(terminalId: try #require(try temp.store.runs(featureId: f).last?.ghosttyTerminalId))
        await model.coordinator.refreshLiveness()
        await model.coordinator.refreshLiveness()
        let stalled = FeatureNotification(
            kind: .sessionEnded, featureId: f, subtitle: "repo",
            body: "#\(f) Dark mode: session ended while in progress.")
        #expect(notifier.posted == [stalled])

        // A relaunched app polling the same ended run stays quiet.
        let next = RecordingNotifier()
        let relaunched = try AppModel(
            storePath: temp.path, launcher: launcher, prChecker: FakePRStatusChecker(),
            configuration: .testing, notifier: next, notificationDefaults: defaults.defaults)
        await relaunched.coordinator.refreshLiveness()
        #expect(next.posted.isEmpty)

        notifier.onOpen?(f)
        #expect(model.featureSelection == [f])

        // A resumed session is a new run, so its end notifies again, unless the setting is off.
        for (enabled, total) in [(true, 2), (false, 2)] {
            defaults.defaults.set(enabled, forKey: NotificationKind.sessionEnded.defaultsKey)
            try await model.coordinator.resume(featureId: f)
            launcher.close(terminalId: try #require(try temp.store.runs(featureId: f).last?.ghosttyTerminalId))
            await model.coordinator.refreshLiveness()
            #expect(notifier.posted.count == total)
        }
    }

    // MARK: - Clicking

    @Test func clickingANotificationRevealsTheFeature() throws {
        let p = try temp.addProject("repo")
        let other = try temp.addProject("other")
        let f = try store.createFeature(projectId: p, title: "Dark mode", status: .review).key
        model.reload()
        model.sidebarSelection = .project(other)
        model.searchText = "nothing matches"
        var opened = 0
        model.openMainWindow = { opened += 1 }

        notifier.onOpen?(f)

        #expect(model.featureSelection == [f])
        #expect(model.sidebarSelection == .allFeatures)
        #expect(model.searchText.isEmpty)
        #expect(model.visibleFeatures.map(\.key).contains(f))
        #expect(model.selectedDetail?.feature.id == f)
        #expect(opened == 1)
    }

    @Test func revealKeepsAScopeAndSearchThatAlreadyShowTheFeature() throws {
        let p = try temp.addProject("repo")
        let f = try store.createFeature(projectId: p, title: "Dark mode", status: .review).key
        model.reload()
        model.sidebarSelection = .reviewQueue
        model.searchText = "dark"
        model.reveal(featureId: f)
        #expect(model.sidebarSelection == .reviewQueue)
        #expect(model.searchText == "dark")
        #expect(model.featureSelection == [f])

        model.reveal(featureId: 9999)
        #expect(model.featureSelection == [f], "a deleted feature changes nothing")
    }
}
