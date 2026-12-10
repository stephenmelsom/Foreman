import ForemanLaunch
import ForemanStore
import SwiftUI

/// The merge confirmation: reads the PR (`gh pr view`), shows its checks, review and branch state, and merges only
/// when the user presses Merge, matching the head commit shown here. A failure shows gh's reason and offers Send Back.
struct MergeSheet: View {
    let model: AppModel
    let featureId: Int64
    @Environment(\.dismiss) private var dismiss

    @State private var phase: Phase = .loading
    @State private var options = MergeOptions(method: .squash)
    /// The extra confirmation while the feature's session is still open.
    @State private var acknowledgedLiveSession = false
    @State private var working = false
    @State private var failure: Failure?

    private enum Phase {
        case loading
        case failed(String)
        case ready(MergePreparation)
    }

    private struct Failure: Equatable {
        var message: String
        var sendBackNote: String
        var headMoved: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Merge Pull Request")
                .font(.headline)
            switch phase {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading the pull request…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 80)
            case .failed(let message):
                MessageBox(systemImage: "exclamationmark.triangle.fill", color: Theme.warning, text: message)
            case .ready(let prep):
                content(prep)
            }
            buttons
        }
        .padding(20)
        .frame(width: 500)
        .task { await load() }
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ prep: MergePreparation) -> some View {
        let pr = prep.status
        VStack(alignment: .leading, spacing: 4) {
            Text(model.feature(id: featureId)?.title ?? prep.featureTitle)
                .font(.title3.weight(.semibold))
            if let url = URL(string: pr.url) {
                Link("#\(pr.number) · \(pr.title)", destination: url)
                    .font(.callout)
                    .help(pr.url)
            }
        }
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow {
                label("Head")
                Text("\(pr.shortHead) → \(pr.baseRefName)")
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .help("Merging requires the PR's head to still be \(pr.headRefOid)")
            }
            GridRow {
                label("Checks")
                ChecksLabel(checks: pr.checks)
            }
            GridRow {
                label("Review")
                ReviewLabel(decision: pr.reviewDecision)
            }
            GridRow {
                label("Branch")
                BranchLabel(status: pr)
            }
        }
        .font(.callout)

        if let warning = prep.liveSessionWarning, prep.refusal == nil {
            VStack(alignment: .leading, spacing: 6) {
                MessageBox(systemImage: "terminal", color: Theme.warning, text: warning)
                Toggle("Merge anyway", isOn: $acknowledgedLiveSession)
                    .font(.callout)
            }
        }

        if let refusal = prep.refusal {
            MessageBox(systemImage: "info.circle", color: .secondary, text: refusal)
        } else if prep.hasAutoMerge {
            autoMergeInfo(pr)
        } else {
            optionsForm(prep)
        }

        if let failure {
            VStack(alignment: .leading, spacing: 8) {
                MessageBox(
                    systemImage: "xmark.octagon.fill", color: Theme.stalled,
                    text: failure.headMoved
                        ? "New commits were pushed after you looked, so nothing was merged.\n\n\(failure.message)"
                        : failure.message)
                HStack {
                    if failure.headMoved {
                        Button("Review Again", systemImage: "arrow.clockwise") { Task { await load() } }
                    }
                    Button("Send Back…", systemImage: "arrow.uturn.backward") {
                        model.requestSendBack(featureId: featureId, note: failure.sendBackNote)
                    }
                    .help("Back to In Progress with this note for the session")
                }
            }
        } else if let note = prep.suggestedSendBackNote, prep.refusal == nil, !prep.hasAutoMerge {
            HStack {
                Text("Not ready to merge?")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Send Back…") { model.requestSendBack(featureId: featureId, note: note) }
                    .buttonStyle(.link)
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
    }

    @ViewBuilder
    private func optionsForm(_ prep: MergePreparation) -> some View {
        let queue = prep.status.isMergeQueueEnabled
        VStack(alignment: .leading, spacing: 8) {
            if queue {
                MessageBox(
                    systemImage: "list.number", color: .secondary,
                    text: "\(prep.status.baseRefName) uses a merge queue: the PR is queued, and the queue sets the merge method.")
            } else {
                Picker("Method", selection: $options.method) {
                    ForEach(prep.repo.allowedMethods.isEmpty ? MergeMethod.allCases : prep.repo.allowedMethods, id: \.self) {
                        Text($0.title).tag($0)
                    }
                }
                .fixedSize()
                Toggle("Delete the branch on GitHub", isOn: $options.deleteBranch)
                    .disabled(options.auto)
                    .help(
                        "gh pr merge --delete-branch. The local branch stays in the feature's worktree; worktree cleanup removes it.")
            }
            if offersAuto(prep.status) {
                Toggle(
                    queue ? "Queue once the requirements pass" : "Merge automatically when the requirements pass",
                    isOn: $options.auto
                )
                .help("gh pr merge --auto")
            }
        }
        .font(.callout)
    }

    /// `--auto` only applies while something still blocks the merge (GitHub refuses it on a clean PR).
    private func offersAuto(_ pr: PRMergeStatus) -> Bool {
        pr.checks.state == .pending || [.blocked, .behind, .unknown].contains(pr.mergeStateStatus)
    }

    private func autoMergeInfo(_ pr: PRMergeStatus) -> some View {
        let method = pr.autoMerge?.method.map { " (\($0.rawValue))" } ?? ""
        let who = pr.autoMerge?.enabledBy.map { " by \($0)" } ?? ""
        return MessageBox(
            systemImage: "clock.arrow.circlepath", color: Theme.queued,
            text: "Auto-merge is on\(method), enabled\(who). GitHub merges the PR once its requirements pass.")
    }

    // MARK: Buttons

    private var buttons: some View {
        HStack {
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            if case .ready(let prep) = phase, prep.refusal == nil {
                if prep.hasAutoMerge {
                    Button("Cancel Auto-Merge", role: .destructive) { Task { await cancelAutoMerge() } }
                        .disabled(working)
                } else {
                    Button(mergeTitle(prep)) { Task { await merge(prep) } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(working || (prep.liveSessionWarning != nil && !acknowledgedLiveSession))
                }
            } else if case .failed = phase {
                Button("Try Again") { Task { await load() } }
            }
            if working { ProgressView().controlSize(.small) }
        }
    }

    private func mergeTitle(_ prep: MergePreparation) -> String {
        if prep.status.isMergeQueueEnabled { return "Add to Merge Queue" }
        if options.auto { return "Enable Auto-Merge" }
        return "Merge"
    }

    // MARK: Actions

    private func load() async {
        phase = .loading
        failure = nil
        acknowledgedLiveSession = false
        do {
            let prep = try await model.prepareMerge(featureId: featureId)
            options = prep.defaultOptions
            if !offersAuto(prep.status) { options.auto = false }
            phase = .ready(prep)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func merge(_ prep: MergePreparation) async {
        working = true
        defer { working = false }
        failure = nil
        do {
            try await model.merge(prep, options: options)
            dismiss()
        } catch let error as MergeFailure {
            failure = Failure(
                message: error.message, sendBackNote: error.sendBackNote(base: prep.status.baseRefName),
                headMoved: error.reason == .headMoved)
        } catch {
            failure = Failure(message: error.localizedDescription, sendBackNote: "", headMoved: false)
        }
    }

    private func cancelAutoMerge() async {
        working = true
        defer { working = false }
        do {
            try await model.cancelAutoMerge(featureId: featureId)
            await load()
        } catch let error as MergeFailure {
            failure = Failure(message: error.message, sendBackNote: "", headMoved: false)
        } catch {
            failure = Failure(message: error.localizedDescription, sendBackNote: "", headMoved: false)
        }
    }
}

/// An icon and a message on a soft background.
private struct MessageBox: View {
    let systemImage: String
    let color: Color
    let text: String

    var body: some View {
        Label {
            Text(text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(color)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Theme.contractBackground, in: .rect(cornerRadius: 8))
    }
}

private struct ChecksLabel: View {
    let checks: PRChecks

    var body: some View {
        let (symbol, color): (String, Color) =
            switch checks.state {
            case .none: ("minus.circle", .secondary)
            case .passing: ("checkmark.circle.fill", Theme.live)
            case .pending: ("clock", Theme.queued)
            case .failing: ("xmark.circle.fill", Theme.stalled)
            }
        Label {
            Text(checks.summary)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
    }
}

private struct ReviewLabel: View {
    let decision: PRReviewDecision?

    var body: some View {
        let (symbol, color): (String, Color) =
            switch decision {
            case .approved: ("checkmark.circle.fill", Theme.live)
            case .changesRequested: ("exclamationmark.circle.fill", Theme.stalled)
            case .reviewRequired: ("person.crop.circle.badge.questionmark", Theme.queued)
            case nil: ("minus.circle", .secondary)
            }
        Label {
            Text(decision?.title ?? "Not required")
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
    }
}

private struct BranchLabel: View {
    let status: PRMergeStatus

    var body: some View {
        let (text, symbol, color): (String, String, Color) =
            if status.isConflicting {
                ("Conflicts with \(status.baseRefName)", "xmark.circle.fill", Theme.stalled)
            } else if status.isBehind {
                ("Behind \(status.baseRefName)", "arrow.down.circle", Theme.queued)
            } else if status.isDraft {
                ("Draft", "pencil.circle", .secondary)
            } else if status.mergeable == .unknown {
                ("Mergeability not computed yet", "questionmark.circle", .secondary)
            } else {
                ("No conflicts", "checkmark.circle.fill", Theme.live)
            }
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
    }
}
