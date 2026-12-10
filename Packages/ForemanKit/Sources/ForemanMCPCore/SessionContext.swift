import Foundation
import ForemanStore

extension ForemanSession {
    /// How many of the newest notes `foreman-mcp context` shows.
    public static let contextNoteCount = 5

    /// The short briefing `foreman-mcp context` prints for the SessionStart hook: the feature this session was
    /// started on, its project, its definition of done and its last few notes. Nil when `$FOREMAN_FEATURE_ID`
    /// isn't set (an ordinary session).
    public func contextMarkdown() throws -> String? {
        guard let id = try environmentFeatureId() else { return nil }
        guard let detail = try store.detail(featureId: id) else {
            return """
                # Foreman feature #\(id)

                This session was started on Foreman feature #\(id), but there is no such feature in the database \
                (\(store.path)). Check with the user before doing anything.
                """
        }
        let f = detail.feature
        let p = detail.project
        var lines = [
            "# Foreman feature #\(id): \(f.title)",
            "",
            "Foreman started this session to work on this feature. Read the full spec with the `get_feature` tool,",
            "report milestones with `add_note`, and finish with `update_feature` (see the foreman skill).",
            "",
            "- Status: \(f.status.rawValue)",
            "- Project: \(p.name) (\(p.repoPath))",
        ]
        if f.priority != 0 { lines.append("- Priority: \(f.priority)") }
        if let branch = f.branch, !branch.isEmpty { lines.append("- Branch: \(branch)") }
        if let pr = f.prUrl, !pr.isEmpty { lines.append("- PR: \(pr)") }
        lines += ["", "## \(detail.contract.markdown)"]

        if let steps = Workflow.markdown(detail.workflow, enforced: detail.contract.enforceSteps) {
            lines += ["", "## \(steps)"]
        }

        let recent = detail.notes.suffix(Self.contextNoteCount)
        if !recent.isEmpty {
            lines += ["", "## Last \(recent.count == 1 ? "note" : "\(recent.count) notes")"]
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            for note in recent {
                let body = note.body.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: "\n  ")
                lines.append("- \(formatter.string(from: note.createdAt)) \(note.kind.rawValue) by \(note.author): \(body)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `markdown` wrapped as a SessionStart hook's JSON output, which Claude Code adds to the session's context.
    public static func sessionStartHookJSON(_ markdown: String) throws -> String {
        let object: [String: Any] = [
            "hookSpecificOutput": [
                "hookEventName": "SessionStart",
                "additionalContext": markdown,
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
}
