import ForemanLaunch
import ForemanStore
import SwiftUI

/// Confirms "Clean Up Closed Worktrees": which done or dropped features' worktrees will be removed, and which are kept
/// and why.
struct WorktreeCleanupSheet: View {
    let model: AppModel
    let plan: WorktreeCleanupPlan
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if plan.candidates.isEmpty {
                    Text("No done or dropped feature of \(plan.projectName) has a worktree left.")
                        .foregroundStyle(.secondary)
                }
                if !plan.toRemove.isEmpty {
                    Section {
                        ForEach(plan.toRemove) { candidate in
                            CandidateRow(candidate: candidate, detail: branchDetail(candidate))
                        }
                    } header: {
                        Text("Will Be Removed (\(plan.toRemove.count))")
                    } footer: {
                        Text(removeFooter)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !plan.kept.isEmpty {
                    Section("Kept (\(plan.kept.count))") {
                        ForEach(plan.kept) { candidate in
                            CandidateRow(candidate: candidate, detail: candidate.blocker?.errorDescription, isKept: true)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            SheetButtons {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(removeTitle, role: .destructive) {
                    model.cleanUpWorktrees(plan)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(plan.toRemove.isEmpty)
            }
        }
        .frame(width: 540, height: 520)
        .navigationTitle("Clean Up Closed Worktrees")
    }

    private var removeTitle: String {
        plan.toRemove.count == 1 ? "Remove 1 Worktree" : "Remove \(plan.toRemove.count) Worktrees"
    }

    private var removeFooter: String {
        let branches = plan.deletesMergedBranches
            ? "Merged branches are deleted too; unmerged ones are kept."
            : "Their branches are kept."
        return "Each folder is removed with git worktree remove, after checking again that it has no uncommitted changes and no open session. \(branches)"
    }

    private func branchDetail(_ candidate: WorktreeCandidate) -> String? {
        guard let branch = candidate.branch else { return nil }
        return plan.deletesMergedBranches ? "\(branch) (deleted if merged)" : branch
    }
}

private struct CandidateRow: View {
    let candidate: WorktreeCandidate
    let detail: String?
    var isKept = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: isKept ? "exclamationmark.triangle.fill" : "arrow.triangle.branch")
                .foregroundStyle(isKept ? Theme.warning : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("#\(candidate.featureId) \(candidate.featureTitle)")
                    .lineLimit(1)
                Text(candidate.name)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(isKept ? Theme.warning : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 1)
    }
}
