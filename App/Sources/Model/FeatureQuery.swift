import ForemanStore
import Foundation

/// What the sidebar selects.
enum SidebarItem: Hashable, Sendable {
    case allFeatures
    /// Features with an unanswered question.
    case needsYou
    case reviewQueue
    case running
    case project(Int64)

    /// Cross-project views show each feature's project name.
    var isCrossProject: Bool {
        if case .project = self { false } else { true }
    }
}

/// One status group in the feature list.
struct FeatureSection: Identifiable, Equatable {
    var status: FeatureStatus
    var features: [Feature]
    var id: FeatureStatus { status }
}

extension Feature {
    /// Saved features always have an id; this is the list and selection key.
    var key: Int64 { id ?? -1 }
}

/// Pure filtering, search and grouping for the feature list (no store, no UI).
enum FeatureQuery {
    /// The features `scope` shows, narrowed by `search`, in the order given.
    static func filter(
        _ features: [Feature],
        scope: SidebarItem,
        search: String,
        projectNames: [Int64: String],
        isLive: (Int64) -> Bool,
        needsAnswer: (Int64) -> Bool = { _ in false }
    ) -> [Feature] {
        let terms = searchTerms(search)
        return features.filter { feature in
            inScope(feature, scope: scope, isLive: isLive, needsAnswer: needsAnswer)
                && matches(feature, terms: terms, projectName: projectNames[feature.projectId])
        }
    }

    static func inScope(
        _ feature: Feature, scope: SidebarItem, isLive: (Int64) -> Bool,
        needsAnswer: (Int64) -> Bool = { _ in false }
    ) -> Bool {
        switch scope {
        case .allFeatures: true
        case .needsYou: needsAnswer(feature.key)
        case .reviewQueue: feature.status == .review
        case .running: isLive(feature.key)
        case .project(let id): feature.projectId == id
        }
    }

    /// Lowercased, whitespace-separated terms.
    static func searchTerms(_ search: String) -> [String] {
        search.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Every term must appear in the title, spec, acceptance, branch or project name. `#12` (or `12`) matches id 12.
    static func matches(_ feature: Feature, terms: [String], projectName: String?) -> Bool {
        guard !terms.isEmpty else { return true }
        let haystack = [feature.title, feature.body, feature.acceptance, feature.branch ?? "", projectName ?? ""]
            .joined(separator: "\n").lowercased()
        return terms.allSatisfy { term in
            let bare = term.hasPrefix("#") ? String(term.dropFirst()) : term
            if let id = Int64(bare), id == feature.id { return true }
            return haystack.contains(term)
        }
    }

    /// Non-empty groups in `FeatureStatus.displayOrder`, keeping the input order within each group.
    static func sections(_ features: [Feature]) -> [FeatureSection] {
        let grouped = Dictionary(grouping: features, by: \.status)
        return FeatureStatus.displayOrder.compactMap { status in
            guard let members = grouped[status], !members.isEmpty else { return nil }
            return FeatureSection(status: status, features: members)
        }
    }

    /// Whether a note arrived within `window` of `now`.
    static func hasRecentActivity(lastNote: Date?, now: Date, window: TimeInterval = 5 * 60) -> Bool {
        guard let lastNote else { return false }
        return now.timeIntervalSince(lastNote) <= window
    }
}
