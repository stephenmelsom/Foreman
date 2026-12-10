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
