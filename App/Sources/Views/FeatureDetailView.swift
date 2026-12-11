import AppKit
import ForemanLaunch
import ForemanStore
import SwiftUI

/// One feature: editable fields, the definition of done, runs, notes and actions.
/// Keyed by feature id in `RootView`, so its drafts reset when the selection changes.
struct FeatureDetailView: View {
    let model: AppModel
    let detail: FeatureDetail

    /// The tmux session's last lines, refreshed while it's shown; nil without a tmux session.
    @State private var sessionOutput: String?

    private var feature: Feature { detail.feature }
    private var featureId: Int64 { feature.key }

    var body: some View {
        let isLive = model.isLive(featureId)
        let hasPreview = model.hasSessionPreview(featureId)
        Form {
            if model.isStalled(feature) {
                Section {
                    SessionEndedBanner(model: model, featureId: featureId)
                }
            }

            Section {
                DetailHeader(model: model, detail: detail, isLive: isLive, isQueued: model.isQueued(featureId))
            }

            if hasPreview, let sessionOutput {
                Section {
                    SessionPreview(output: sessionOutput)
                } header: {
                    HStack {
                        Text(isLive ? "Session" : "Session (ended)")
                        Spacer()
                        Button("Show in Ghostty") { model.focus(featureId: featureId) }
                            .buttonStyle(.link)
                            .font(.callout)
                    }
                }
            }

            Section("Details") {
                Picker("Status", selection: statusBinding) {
                    ForEach(FeatureStatus.displayOrder, id: \.self) { status in
                        Label(status.title, systemImage: Theme.symbol(for: status)).tag(status)
                    }
                }
                Stepper(value: priorityBinding, in: 0...9) {
                    LabeledContent("Priority") {
                        HStack(spacing: 6) {
                            Text(feature.priority == 0 ? "Normal" : "\(feature.priority)")
                                .monospacedDigit()
                            PriorityIndicator(priority: feature.priority)
                        }
                    }
                }
                LabeledContent("Project", value: detail.project.name)
                let layers = model.settingLayers(feature: feature, projectId: feature.projectId)
                LabeledContent("Model") {
                    CommittingModelField(
                        stored: feature.model ?? "",
                        placeholder: inheritedPrompt(layers.model, below: .feature) { $0 }
                    ) { [model, featureId] text in
                        model.updateFeature(id: featureId, FeatureChange(model: text))
                    }
                }
                LabeledContent("Effort") {
                    EffortPicker(
                        effort: effortBinding,
                        placeholder: inheritedPrompt(layers.effort, below: .feature, describe: \.rawValue))
                }
                LabeledContent("Subagents") {
                    SubagentPolicyField(
                        policy: feature.subagents,
                        placeholder: inheritedPrompt(layers.subagents, below: .feature, describe: \.summary),
                        knownTypes: { [model, project = detail.project] in model.knownAgentTypes(project: project) }
                    ) { [model, featureId] policy in
                        model.updateFeature(
                            id: featureId, FeatureChange(subagents: policy, clearSubagents: policy == nil))
                    }
                }
                .help(effectiveSubagentsHelp(layers.subagents))
                BranchAndPRRows(feature: feature)
            }

            DependenciesSection(model: model, detail: detail)

            // The commit closures capture this view's feature id, so a draft committed as the view goes away (the
            // selection moved on) is saved to the feature it was typed into.
            MarkdownEditor(title: "Spec", text: feature.body, placeholder: "Describe the feature in markdown.") {
                [model, featureId] text in
                model.updateFeature(id: featureId, FeatureChange(body: text))
            }

            MarkdownEditor(
                title: "Acceptance Criteria", text: feature.acceptance, placeholder: "What must be true when it's done?"
            ) { [model, featureId] text in
                model.updateFeature(id: featureId, FeatureChange(acceptance: text))
            }

            Section {
                DefinitionOfDoneBox(markdown: detail.contract.markdown)
            } header: {
                HStack {
                    Text("Definition of Done")
                    Spacer()
                    Button("Project Settings…") {
                        if let id = detail.project.id { model.activeSheet = .projectSettings(id) }
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                }
            }

            FeatureStepsSection(model: model, detail: detail)

            if feature.status.isClosed, let path = model.worktreePath(detail) {
                Section("Worktree") {
                    WorktreeRow(model: model, detail: detail, path: path)
                }
            }

            Section("Runs") {
                if detail.runs.isEmpty {
                    Text("Not executed yet.")
                        .foregroundStyle(.secondary)
                } else {
                    if detail.runs.count > 1 {
                        UsageRow(title: "Total", totals: RunTotals(runs: detail.runs))
                    }
                    ForEach(detail.runs, id: \.id) { run in
                        RunRow(run: run, isLive: isLive && run.id == detail.runs.last?.id)
                    }
                }
            }

            Section("Notes") {
                NotesTimeline(
                    notes: detail.notes, isClosed: feature.status.isClosed,
                    onAnswer: { [model, featureId] questionId, text in
                        model.answer(questionId: questionId, featureId: featureId, text: text)
                    },
                    onMarkAnswered: { [model] questionId in model.markAnswered(questionId: questionId) })
                AddNoteField { text in model.addNote(featureId: featureId, body: text) }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(feature.title)
        .navigationSubtitle("#\(featureId) · \(detail.project.name)")
        .task(id: PreviewKey(run: detail.runs.last?.id, hasPreview: hasPreview, isLive: isLive)) {
            guard hasPreview else {
                sessionOutput = nil
                return
            }
            // Live: every 2 s. Ended: the dead pane doesn't change, so once.
            repeat {
                sessionOutput = await model.recentOutput(featureId: featureId, lines: SessionPreview.lines)
                guard isLive else { return }
                try? await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        }
    }

    private struct PreviewKey: Equatable {
        var run: Int64?
        var hasPreview: Bool
        var isLive: Bool
    }

    private var statusBinding: Binding<FeatureStatus> {
        Binding(
            get: { feature.status },
            set: { model.setStatus(featureId: featureId, to: $0) })
    }

    /// "Execute starts this feature with subagents: Off (from Project default)."
    private func effectiveSubagentsHelp(_ layers: SettingLayers<SubagentPolicy>) -> String {
        guard let winner = layers.winner else { return "Execute starts this feature with subagents allowed (no flags)." }
        return "Execute starts this feature with subagents: \(winner.value.summary) (from \(winner.level.title))."
    }

    private var effortBinding: Binding<ClaudeEffort?> {
        Binding(
            get: { feature.effort },
            set: { model.updateFeature(id: featureId, FeatureChange(effort: $0, clearEffort: $0 == nil)) })
    }

    private var priorityBinding: Binding<Int> {
        Binding(
            get: { feature.priority },
            set: { model.updateFeature(id: featureId, FeatureChange(priority: $0)) })
    }
}

/// The last lines of a tmux session's screen, as text: wide lines scroll sideways rather than wrap.
private struct SessionPreview: View {
    static let lines = 16
    let output: String

    var body: some View {
        ScrollView(.horizontal) {
            Text(output.isEmpty ? "(nothing on screen yet)" : output)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(output.isEmpty ? .secondary : .primary)
                .textSelection(.enabled)
                .fixedSize()
                .padding(8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.contractBackground, in: .rect(cornerRadius: 8))
        .accessibilityLabel("Session output")
    }
}

/// Shown while the feature is stalled: in progress, but its session ended.
private struct SessionEndedBanner: View {
    let model: AppModel
    let featureId: Int64

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.stalled)
                .font(.title3)
            VStack(alignment: .leading, spacing: 6) {
                Text("Session ended")
                    .font(.headline)
                Text("This feature is still In Progress, but its session ended, so nothing is working on it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Resume", systemImage: "arrow.clockwise") { model.resume(featureId: featureId) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canResume(featureId))
                        .help("Reopen the latest session with claude --resume")
                    Button("Send Back to Ready", systemImage: "arrow.uturn.backward") {
                        model.sendBackToReady(featureId: featureId)
                    }
                    .help("Move it back to Ready, to execute afresh later")
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Theme.stalledBackground, in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }
}

/// Title, status line and the action buttons.
private struct DetailHeader: View {
    let model: AppModel
    let detail: FeatureDetail
    let isLive: Bool
    let isQueued: Bool

    private var feature: Feature { detail.feature }
    private var id: Int64 { feature.key }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CommittingTextField(text: feature.title, prompt: "Title") { [model, id] title in
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                model.updateFeature(id: id, FeatureChange(title: trimmed))
            }
            .font(.title2.weight(.semibold))
            .labelsHidden()

            HStack(spacing: 8) {
                StatusPill(status: feature.status)
                if isLive { TagBadge.live }
                if model.isStalled(feature) { TagBadge.stalled }
                if let pending = model.pendingMerge(id) { TagBadge.pendingMerge(pending) }
                if isQueued {
                    TagBadge.queued
                    Button("Remove from Queue") { model.removeFromQueue(featureId: id) }
                        .buttonStyle(.link)
                        .font(.caption)
                }
                Text("#\(id) · \(detail.project.name) · created by \(feature.createdBy)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ViewThatFits(in: .horizontal) {
                actions(iconOnly: false)
                actions(iconOnly: true)
            }
        }
        .padding(.vertical, 4)
    }

    /// Execute, Resume, Focus, Send Back, Drop. Icon-only when the column is too narrow for titles.
    private func actions(iconOnly: Bool) -> some View {
        HStack(spacing: 8) {
            let canExecute = model.canExecute(id)
            Button("Execute", systemImage: "play.fill") { model.requestExecute(featureIds: [id]) }
                .keyboardShortcut(.return, modifiers: .command)
                .prominent(canExecute)
                .disabled(!canExecute)
                .help(model.executeRefusal(id) ?? "Execute (⌘↩)")
            Button("Resume", systemImage: "arrow.clockwise") { model.resume(featureId: id) }
                .disabled(!model.canResume(id))
                .help(isLive ? "The session is still open: use Focus" : "Reopen the latest session with claude --resume")
            Button("Focus", systemImage: "macwindow") { model.focus(featureId: id) }
                .prominent(isLive)
                .disabled(!isLive)
                .help("Bring the session's terminal to the front")
            Spacer(minLength: 8)
            if feature.status == .review {
                let mergeRefusal = model.mergeRefusal(id)
                Button("Merge…", systemImage: "arrow.triangle.merge") { model.requestMerge(featureId: id) }
                    .prominent(mergeRefusal == nil)
                    .disabled(mergeRefusal != nil)
                    .help(mergeRefusal ?? "Review the PR's checks and merge it (gh pr merge)")
            }
            Button("Send Back…", systemImage: "arrow.uturn.backward") { model.requestSendBack(featureId: id) }
                .disabled(feature.status != .review)
                .help("Request changes: back to In Progress with a note")
            Button("Drop", systemImage: "xmark.circle", role: .destructive) { model.drop(featureId: id) }
                .disabled(feature.status == .dropped)
                .help("Drop this feature")
        }
        .labelStyle(ActionLabelStyle(iconOnly: iconOnly))
        .fixedSize(horizontal: !iconOnly, vertical: false)
    }
}

extension View {
    /// The bordered-prominent style when `isPrimary`, else the default.
    @ViewBuilder
    func prominent(_ isPrimary: Bool) -> some View {
        if isPrimary { buttonStyle(.borderedProminent) } else { self }
    }
}

private struct ActionLabelStyle: LabelStyle {
    let iconOnly: Bool

    func makeBody(configuration: Configuration) -> some View {
        if iconOnly {
            Label(configuration)
                .labelStyle(.iconOnly)
        } else {
            Label(configuration)
                .labelStyle(.titleAndIcon)
        }
    }
}

private struct BranchAndPRRows: View {
    let feature: Feature

    var body: some View {
        LabeledContent("Branch") {
            if let branch = feature.branch, !branch.isEmpty {
                Text(branch)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
            } else {
                Text("None").foregroundStyle(.secondary)
            }
        }
        LabeledContent("Pull Request") {
            if let urlString = feature.prUrl, let url = URL(string: urlString) {
                HStack(spacing: 6) {
                    Link(prLabel(url), destination: url)
                        .help(urlString)
                    if let state = feature.prState {
                        Text(state.rawValue.capitalized)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .foregroundStyle(Theme.color(for: state))
                            .background(Theme.color(for: state).opacity(0.15), in: .capsule)
                    }
                    if feature.prState != .merged {
                        PRSignalBadges(signals: feature.prSignals)
                    }
                }
            } else {
                Text("None").foregroundStyle(.secondary)
            }
        }
    }

    /// `owner/repo#61` for GitHub URLs, else the URL.
    private func prLabel(_ url: URL) -> String {
        let parts = url.pathComponents.filter { $0 != "/" }
        if parts.count >= 4, parts[2] == "pull" { return "\(parts[0])/\(parts[1])#\(parts[3])" }
        return url.absoluteString
    }
}

/// The feature's worktree folder, and Clean Up Worktree once the feature is done or dropped.
private struct WorktreeRow: View {
    let model: AppModel
    let detail: FeatureDetail
    let path: String

    private var id: Int64 { detail.feature.key }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label((path as NSString).lastPathComponent, systemImage: "arrow.triangle.branch")
                    .font(.body.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
                Button("Reveal in Finder", systemImage: "arrow.right.circle") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Reveal in Finder")
                Spacer()
                let refusal = model.worktreeCleanupRefusal(id)
                Button("Clean Up Worktree", systemImage: "trash") { model.cleanUpWorktree(featureId: id) }
                    .disabled(refusal != nil)
                    .help(refusal ?? "Remove this worktree with git worktree remove")
            }
            Text(hint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hint: String {
        let branch = detail.project.deleteMergedBranch
            ? "Its branch is deleted too, if merged."
            : "Its branch is kept."
        return "Clean Up removes the folder unless it has uncommitted changes or an open session. \(branch)"
    }
}

private struct DefinitionOfDoneBox: View {
    let markdown: String

    var body: some View {
        MarkdownPreview(markdown: markdown)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Theme.contractBackground, in: .rect(cornerRadius: 8))
    }
}

/// A sum over several runs: "Total  1h 5m · 1.2M in · 34k out · ~$2.10".
struct UsageRow: View {
    let title: String
    let totals: RunTotals

    var body: some View {
        if let summary = totals.summary {
            LabeledContent(title) {
                Text(totals.isPartial ? "\(summary) · partial" : summary)
                    .monospacedDigit()
            }
            .help(totals.detail)
        }
    }
}

private struct RunRow: View {
    let run: Run
    let isLive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(run.startedAt, format: .dateTime.month().day().hour().minute())
                Text("(\(run.startedAt, format: .relative(presentation: .named)))")
                    .foregroundStyle(.secondary)
                Spacer()
                if isLive {
                    TagBadge.live
                } else {
                    Text("Ended")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 4) {
                Text(run.sessionId)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Button("Copy Session ID", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(run.sessionId, forType: .string)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Copy session id")
            }
            let settings = [
                run.model, run.effort.map { "\($0.rawValue) effort" }, SubagentPolicyText.short(run.subagents),
            ].compactMap(\.self)
            Label(
                settings.isEmpty ? "Claude's defaults" : settings.joined(separator: " · "),
                systemImage: "cpu"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .help("The --model, --effort and subagent policy this session started with. Resume keeps them.")
            let totals = RunTotals(runs: [run])
            if let summary = totals.summary {
                Label(totals.isPartial && !isLive ? "\(summary) · partial" : summary, systemImage: "gauge.with.needle")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .help(totals.detail)
            }
            if let worktree = run.worktreeName {
                Label(worktree, systemImage: "arrow.triangle.branch")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Label(run.workingDirectory, systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 2)
    }
}
