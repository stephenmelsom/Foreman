import ForemanLaunch
import ForemanStore
import Foundation

/// Finds the status and PR changes (state, checks, review decision) worth a notification by comparing each feature with the state it last saw.
///
/// The last-seen state is kept in `UserDefaults` (one entry per database), so a change is reported once even across
/// relaunches: a change made while the app was closed is reported at the next launch, and nothing already seen is
/// reported again. The very first time it runs (no saved state) it only records a baseline.
/// Sessions write to the database from other processes, so changes are found here rather than where they're written.
struct FeatureStateTracker {
    struct State: Codable, Equatable {
        var status: FeatureStatus
        var prState: PRState?
        var prChecks: PRCheckState?
        var prReviewDecision: PRReviewDecision?
        /// Nil in state saved before checks and reviews were tracked: its nil `prChecks` and `prReviewDecision` mean
        /// "not recorded", so what the PR shows at the first look isn't announced as new.
        var signalsRecorded: Bool?
    }

    enum Change: Equatable {
        case reachedReview(Int64)
        case merged(Int64)
        case prClosed(Int64)
        case checksFailing(Int64)
        case changesRequested(Int64)
    }

    let defaults: UserDefaults
    let key: String
    /// Nil until the first `changes(in:)` when nothing was saved.
    private(set) var states: [Int64: State]?

    init(defaults: UserDefaults, databasePath: String) {
        self.defaults = defaults
        key = "notify.lastSeen.\(databasePath)"
        if let data = defaults.data(forKey: key),
            let saved = try? JSONDecoder().decode([String: State].self, from: data)
        {
            states = Dictionary(uniqueKeysWithValues: saved.compactMap { k, v in Int64(k).map { ($0, v) } })
        }
    }

    /// The changes since the last call (or the last launch), in feature order. Remembers `features` as seen.
    /// Features it hasn't seen before report nothing.
    mutating func changes(in features: [Feature]) -> [Change] {
        var current: [Int64: State] = [:]
        for feature in features {
            guard let id = feature.id else { continue }
            current[id] = State(
                status: feature.status, prState: feature.prState, prChecks: feature.prChecks,
                prReviewDecision: feature.prReviewDecision, signalsRecorded: true)
        }
        defer { save(current) }
        guard let previous = states else { return [] }
        var out: [Change] = []
        for feature in features {
            guard let id = feature.id, let old = previous[id], let new = current[id] else { continue }
            if new.status == .review, old.status != .review { out.append(.reachedReview(id)) }
            if new.prState == .merged, old.prState != .merged { out.append(.merged(id)) }
            if new.prState == .closed, old.prState != .closed { out.append(.prClosed(id)) }
            // Only an open PR needs attention: a merged or closed one has nothing left to fix.
            guard old.signalsRecorded == true, new.prState == .open else { continue }
            if new.prChecks == .failing, old.prChecks != .failing { out.append(.checksFailing(id)) }
            if new.prReviewDecision == .changesRequested, old.prReviewDecision != .changesRequested {
                out.append(.changesRequested(id))
            }
        }
        return out
    }

    private mutating func save(_ current: [Int64: State]) {
        guard current != states else { return }
        states = current
        let encoded = Dictionary(uniqueKeysWithValues: current.map { (String($0.key), $0.value) })
        if let data = try? JSONEncoder().encode(encoded) { defaults.set(data, forKey: key) }
    }
}

/// Turns feature changes and coordinator events into notifications, honouring the per-kind Settings toggles.
@MainActor
final class NotificationController {
    let notifier: any FeatureNotifier
    /// Where the Settings toggles live.
    let defaults: UserDefaults
    private var tracker: FeatureStateTracker
    /// The `UserDefaults` key of the newest note id whose questions were announced (one per database).
    private let questionKey: String

    init(notifier: any FeatureNotifier, defaults: UserDefaults, databasePath: String) {
        self.notifier = notifier
        self.defaults = defaults
        tracker = FeatureStateTracker(defaults: defaults, databasePath: databasePath)
        questionKey = "notify.lastQuestion.\(databasePath)"
    }

    /// Call with every fresh read. Announces each unanswered question once, across relaunches too. The very first
    /// time (nothing saved) it only records where to start from: "Needs You" already lists what is waiting.
    func questionsChanged(store: FeatureStore, features: [Feature], projectNames: [Int64: String]) throws {
        guard let seen = (defaults.object(forKey: questionKey) as? NSNumber)?.int64Value else {
            defaults.set(NSNumber(value: try store.lastNoteId()), forKey: questionKey)
            return
        }
        let questions = try store.unansweredQuestions(after: seen)
        guard let newest = questions.last?.id else { return }
        defaults.set(NSNumber(value: newest), forKey: questionKey)
        for question in questions {
            // A feature created since `features` was read is looked up on its own.
            let known = features.first { $0.id == question.featureId }
            guard let feature = try known ?? store.feature(id: question.featureId) else { continue }
            post(.question, feature, projectNames, body: "\(Self.label(feature)): \(question.body)")
        }
    }

    /// Call with every fresh read of the features. `statusAuthor` gives the author of a feature's latest status
    /// change: a move to review the user made themselves isn't announced back to them.
    func featuresChanged(
        _ features: [Feature], projectNames: [Int64: String], statusAuthor: (Int64) -> String?
    ) {
        let changes = tracker.changes(in: features)
        guard !changes.isEmpty else { return }
        let byId = Dictionary(features.compactMap { f in f.id.map { ($0, f) } }, uniquingKeysWith: { a, _ in a })
        for change in changes {
            switch change {
            case .reachedReview(let id):
                guard let feature = byId[id], statusAuthor(id) != Author.user else { continue }
                post(.review, feature, projectNames, body: Self.label(feature))
            case .merged(let id):
                guard let feature = byId[id] else { continue }
                post(.merged, feature, projectNames, body: Self.label(feature))
            case .prClosed(let id):
                guard let feature = byId[id] else { continue }
                post(.prClosed, feature, projectNames, body: "\(Self.label(feature)) was closed without merging.")
            case .checksFailing(let id):
                guard let feature = byId[id] else { continue }
                post(.checksFailing, feature, projectNames, body: "\(Self.label(feature)) has failing CI checks.")
            case .changesRequested(let id):
                guard let feature = byId[id] else { continue }
                post(.changesRequested, feature, projectNames, body: "A reviewer requested changes on \(Self.label(feature)).")
            }
        }
    }

    /// Call with every `CoordinatorEvent`, and the feature as stored now.
    func handle(_ event: CoordinatorEvent, feature: Feature?, projectNames: [Int64: String]) {
        guard let feature else { return }
        switch event {
        case .queuedFeatureStarted:
            post(.queuedStarted, feature, projectNames, body: Self.label(feature))
        case .launchFailed(_, let reason):
            post(.launchFailed, feature, projectNames, body: "\(Self.label(feature)): \(reason)")
        case .sessionEnded:
            // A session that finished its work (review, done, dropped) ending is expected.
            guard !(feature.status == .review || feature.status.isClosed) else { return }
            post(.sessionEnded, feature, projectNames,
                body: "\(Self.label(feature)): session ended while \(feature.status.title.lowercased()).")
        case .conflictSentBack:
            post(.mergeConflict, feature, projectNames,
                body: "\(Self.label(feature)) conflicts with its base branch: sent back to resolve them.")
        }
    }

    private func post(_ kind: NotificationKind, _ feature: Feature, _ projectNames: [Int64: String], body: String) {
        guard kind.isEnabled(in: defaults), let id = feature.id else { return }
        notifier.post(
            FeatureNotification(kind: kind, featureId: id, subtitle: projectNames[feature.projectId] ?? "", body: body))
    }

    static func label(_ feature: Feature) -> String { "#\(feature.key) \(feature.title)" }
}
