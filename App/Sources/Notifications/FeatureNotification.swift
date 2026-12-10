import ForemanStore
import Foundation

/// The kinds of event Foreman can notify about. Each can be turned off in Settings (`defaultsKey`, on by default).
///
/// New kinds add a case here and get a Settings toggle, the delivery and the click-to-open
/// behaviour for free.
enum NotificationKind: String, CaseIterable, Identifiable, Sendable {
    case question
    case review
    case merged
    case prClosed = "pr_closed"
    case checksFailing = "checks_failing"
    case changesRequested = "changes_requested"
    case queuedStarted = "queued_started"
    case launchFailed = "launch_failed"
    case sessionEnded = "session_ended"
    case mergeConflict = "merge_conflict"

    var id: String { rawValue }

    /// The Settings toggle's label.
    var settingsTitle: String {
        switch self {
        case .question: "A session asks a question"
        case .review: "A feature is ready for review"
        case .merged: "A pull request merged"
        case .prClosed: "A pull request closed without merging"
        case .checksFailing: "A pull request's checks failed"
        case .changesRequested: "A reviewer requested changes"
        case .queuedStarted: "A queued feature started"
        case .launchFailed: "A queued feature failed to start"
        case .sessionEnded: "A session ended before review"
        case .mergeConflict: "A pull request has merge conflicts"
        }
    }

    /// The notification's title.
    var title: String {
        switch self {
        case .question: "Needs Your Answer"
        case .review: "Ready for Review"
        case .merged: "Pull Request Merged"
        case .prClosed: "Pull Request Closed"
        case .checksFailing: "Checks Failing"
        case .changesRequested: "Changes Requested"
        case .queuedStarted: "Queued Feature Started"
        case .launchFailed: "Couldn't Start Feature"
        case .sessionEnded: "Session Ended"
        case .mergeConflict: "Resolving Merge Conflicts"
        }
    }

    /// The `UserDefaults` key of its Settings toggle.
    var defaultsKey: String { "notify.\(rawValue)" }

    func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: defaultsKey) == nil ? true : defaults.bool(forKey: defaultsKey)
    }
}

/// One notification to show: what happened to which feature.
struct FeatureNotification: Equatable, Sendable {
    var kind: NotificationKind
    var featureId: Int64
    /// The project's name, shown as the subtitle.
    var subtitle: String
    var body: String

    var title: String { kind.title }

    /// The `userInfo` key that carries `featureId`, so a click can open the feature.
    static let featureIdKey = "featureId"
}

/// Delivers notifications. The real one uses `UNUserNotificationCenter`; tests record them.
@MainActor
protocol FeatureNotifier: AnyObject {
    /// Called with the feature id when the user clicks a delivered notification.
    var onOpen: ((Int64) -> Void)? { get set }
    /// Asks macOS for permission (once; later calls do nothing visible).
    func requestAuthorization()
    func post(_ notification: FeatureNotification)
}
