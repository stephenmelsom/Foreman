import ForemanStore
import Foundation

/// The "Show in menu bar" setting. On by default.
enum MenuBarSettings {
    static let enabledKey = "showMenuBarExtra"

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) == nil ? true : defaults.bool(forKey: enabledKey)
    }
}

/// What the menu bar menu shows, read from the model.
struct MenuBarSummary: Equatable {
    /// Why a feature is waiting for the user.
    enum Need: Equatable {
        case question(String)
        case stalled
    }

    struct Attention: Equatable, Identifiable {
        var feature: Feature
        var need: Need
        var id: Int64 { feature.key }
    }

    /// Features with a live session.
    var running: [Feature]
    /// Open questions first, then stalled sessions; each feature once.
    var needsYou: [Attention]
    var review: [Feature]
    var queuedCount: Int

    @MainActor
    init(model: AppModel) {
        let features = model.features
        running = features.filter { model.isLive($0.key) }
        let asking = features.compactMap { feature in
            model.openQuestions[feature.key].map { Attention(feature: feature, need: .question($0.body)) }
        }
        let stalled = features
            .filter { model.openQuestions[$0.key] == nil && model.isStalled($0) }
            .map { Attention(feature: $0, need: .stalled) }
        needsYou = asking + stalled
        review = features.filter { $0.status == .review }
        queuedCount = model.coordinator.queue.count
    }

    /// A menu item's text: `#12 Title`, the title cut to `limit` characters.
    static func title(_ feature: Feature, limit: Int = 48) -> String {
        "#\(feature.key) \(shortened(feature.title, limit: limit))"
    }

    /// The first line of `text`, cut to `limit` characters with an ellipsis.
    static func shortened(_ text: String, limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard line.count > limit else { return line }
        return line.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The feature's PR as a web link, if it has one.
    static func pullRequestURL(_ feature: Feature) -> URL? {
        guard let text = feature.prUrl?.trimmingCharacters(in: .whitespaces), let url = URL(string: text),
            url.scheme == "https" || url.scheme == "http"
        else { return nil }
        return url
    }
}
