import ForemanLaunch
import ForemanStore
import SwiftUI

/// A capsule with the status title, tinted by status.
struct StatusPill: View {
    let status: FeatureStatus

    var body: some View {
        Text(status.title)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(Theme.color(for: status))
            .background(Theme.color(for: status).opacity(0.15), in: .capsule)
            .accessibilityLabel("Status: \(status.title)")
    }
}

/// `!`, `!!`, `!!!` for priority 1, 2, 3+.
struct PriorityIndicator: View {
    let priority: Int

    var body: some View {
        if priority > 0 {
            Text(String(repeating: "!", count: min(priority, 3)))
                .font(.caption.weight(.heavy))
                .foregroundStyle(Theme.priority)
                .help("Priority \(priority)")
                .accessibilityLabel("Priority \(priority)")
        }
    }
}

/// A small coloured capsule with an icon, e.g. "Live" or "Queued".
struct TagBadge: View {
    let title: String
    let systemImage: String
    let color: Color

    var body: some View {
        Label(title, systemImage: systemImage)
            .labelStyle(.titleAndIcon)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: .capsule)
    }

    static let live = TagBadge(title: "Live", systemImage: "terminal", color: Theme.live)
    static let queued = TagBadge(title: "Queued", systemImage: "clock", color: Theme.queued)
    static let stalled = TagBadge(title: "Stalled", systemImage: "exclamationmark.triangle", color: Theme.stalled)
    static let blocked = TagBadge(title: "Blocked", systemImage: "link", color: Theme.blocked)

    /// A PR waiting on GitHub after a merge from the app: "Auto-merge", "Queued" or "Merging".
    static func pendingMerge(_ pending: PendingMerge) -> some View {
        let (symbol, help) =
            switch pending {
            case .autoMerge:
                ("clock.arrow.circlepath", "Auto-merge is on: GitHub merges the PR once its requirements pass.")
            case .queued: ("list.number", "The PR is in its base branch's merge queue.")
            case .merging: ("arrow.triangle.merge", "Merged with gh; waiting for GitHub to report it.")
            }
        return TagBadge(title: pending.title, systemImage: symbol, color: Theme.merge).help(help)
    }
}

/// A project's name in a capsule tinted with its colour, for lists that mix projects.
struct ProjectTag: View {
    let id: Int64
    let name: String

    var body: some View {
        TagBadge(title: name, systemImage: "folder.fill", color: Theme.color(forProject: id))
            .lineLimit(1)
            .help(name)
            .accessibilityLabel("Project: \(name)")
    }
}

/// The PR's checks rollup, review decision and merge conflicts, as of the last PR refresh: capsules with titles, or
/// (`compact`) just the tinted symbols, for list rows. Shows nothing for a PR without checks, a decision or conflicts
/// ("review required" is no decision yet, so it shows nothing either).
struct PRSignalBadges: View {
    let signals: PRSignals
    var compact = false

    var body: some View {
        HStack(spacing: compact ? 4 : 6) {
            if let checks = signals.checks {
                badge(
                    title: Self.title(for: checks), systemImage: Theme.symbol(for: checks),
                    color: Theme.color(for: checks))
            }
            if let review = signals.reviewDecision, review != .reviewRequired {
                badge(
                    title: review.title, systemImage: Theme.symbol(for: review),
                    color: Theme.color(for: review))
            }
            if signals.conflicting == true {
                badge(title: "Conflicts", systemImage: "arrow.triangle.branch", color: Theme.conflict)
            }
        }
    }

    @ViewBuilder
    private func badge(title: String, systemImage: String, color: Color) -> some View {
        if compact {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
                .help(title)
                .accessibilityLabel(title)
        } else {
            TagBadge(title: title, systemImage: systemImage, color: color)
                .accessibilityLabel(title)
        }
    }

    static func title(for checks: PRCheckState) -> String {
        switch checks {
        case .pending: "Checks running"
        case .passing: "Checks passing"
        case .failing: "Checks failing"
        }
    }
}
