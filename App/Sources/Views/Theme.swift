import ForemanStore
import SwiftUI

/// Every colour the app uses. Views never name a colour directly.
enum Theme {
    static func color(for status: FeatureStatus) -> Color {
        switch status {
        case .idea: .gray
        case .ready: .teal
        case .inProgress: .blue
        case .review: .purple
        case .done: .green
        case .dropped: Color(nsColor: .tertiaryLabelColor)
        }
    }

    static func symbol(for status: FeatureStatus) -> String {
        switch status {
        case .idea: "lightbulb"
        case .ready: "tray.full"
        case .inProgress: "hammer"
        case .review: "eye"
        case .done: "checkmark.circle"
        case .dropped: "xmark.circle"
        }
    }

    static func color(for prState: PRState) -> Color {
        switch prState {
        case .open: .green
        case .merged: .purple
        case .closed: .red
        }
    }

    static func color(for checks: PRCheckState) -> Color {
        switch checks {
        case .pending: .orange
        case .passing: .green
        case .failing: .red
        }
    }

    static func symbol(for checks: PRCheckState) -> String {
        switch checks {
        case .pending: "clock"
        case .passing: "checkmark.circle"
        case .failing: "xmark.circle"
        }
    }

    static func color(for review: PRReviewDecision) -> Color {
        switch review {
        case .approved: .green
        case .changesRequested: .red
        case .reviewRequired: .secondary
        }
    }

    static func symbol(for review: PRReviewDecision) -> String {
        switch review {
        case .approved: "checkmark.seal"
        case .changesRequested: "exclamationmark.bubble"
        case .reviewRequired: "person.crop.circle.badge.questionmark"
        }
    }

    /// A running session.
    static let live = Color.green
    /// Waiting in the Execute queue.
    static let queued = Color.orange
    /// Waiting on blockers that aren't done.
    static let blocked = Color.gray
    /// A PR waiting on auto-merge or a merge queue.
    static let merge = Color.purple
    /// In progress, but its session ended.
    static let stalled = Color.red
    static let stalledBackground = Color.red.opacity(0.10)
    /// A note arrived in the last few minutes.
    static let activity = Color.accentColor
    /// Priority above normal.
    static let priority = Color.orange
    /// Background tint and accent of notes Claude wrote.
    static let claudeAccent = Color(red: 0.85, green: 0.47, blue: 0.34)
    static let claudeNoteBackground = claudeAccent.opacity(0.10)
    /// Background of notes the user or Foreman wrote.
    static let humanNoteBackground = Color(nsColor: .quaternarySystemFill)
    /// Questions for the human stand out.
    static let question = Color.yellow
    static let questionBorder = Color.yellow.opacity(0.7)
    /// The coordinator's error banner.
    static let warning = Color.orange
    /// A PR that conflicts with its base branch.
    static let conflict = Color.red
    static let warningBackground = Color.orange.opacity(0.12)
    /// Soft fill behind the definition of done.
    static let contractBackground = Color(nsColor: .quaternarySystemFill)

    /// Project colours, so cross-project lists show at a glance which project a feature belongs to. Ids are
    /// sequential, so the first `projectPalette.count` projects all get different colours.
    static let projectPalette: [Color] = [.blue, .orange, .pink, .teal, .indigo, .brown, .mint, .cyan, .yellow, .purple]

    static func color(forProject id: Int64) -> Color {
        projectPalette[projectPaletteIndex(id)]
    }

    /// `id` mod the palette size, never negative (views fall back to id -1 for a project without one).
    static func projectPaletteIndex(_ id: Int64) -> Int {
        let count = Int64(projectPalette.count)
        return Int((id % count + count) % count)
    }
}
