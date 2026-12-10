import AppKit
import ForemanLaunch
import ForemanStore
import SwiftUI

struct ProjectSettingsSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    /// A copy edited locally and written on Save. Seeded once from the project passed in.
    @State private var project: Project
    /// What the repo allows (`gh repo view`), once known. Nil: every method is offered.
    @State private var repoSettings: RepoMergeSettings?
    /// The user's and the repo's agent files, read once when the sheet opens.
    @State private var discoveredAgents: [String] = []

    init(model: AppModel, project: Project) {
        self.model = model
        _project = State(initialValue: project)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $project.name)
                    LabeledContent("Repository") {
                        HStack(spacing: 6) {
                            Text(project.repoPath)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .foregroundStyle(.secondary)
                            Button("Reveal in Finder", systemImage: "arrow.right.circle") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.repoPath)])
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Reveal in Finder")
                        }
                    }
                }

                Section("Sessions") {
                    Toggle("Run each feature in its own worktree", isOn: $project.useWorktree)
                    Toggle("Remove a feature's worktree when its PR merges", isOn: $project.cleanUpOnMerge)
                        .help(
                            "Uncommitted changes keep it, and so does an open session until it ends. Foreman ends a "
                                + "tmux session once its claude is idle at the prompt.")
                    Toggle("Delete the local branch too, when merged", isOn: $project.deleteMergedBranch)
                        .help("Applies to every worktree cleanup. git branch -d still refuses a branch it can't see merged.")
                    Toggle("Send back when checks fail or changes are requested", isOn: $project.sendBackOnFailure)
                        .help(
                            "A feature in review moves back to In Progress, with the failing checks as the reason. "
                                + "Off: Foreman only adds a note.")
                    Toggle("Resolve merge conflicts automatically", isOn: $project.resolveConflicts)
                        .help(
                            "When a feature in review's PR starts conflicting with its base branch, it moves back to "
                                + "In Progress and its session is told to rebase and resolve the conflicts (within the "
                                + "parallel cap). Off: Foreman only adds a note.")
                    let global = model.settingLayers(feature: nil, projectId: nil)
                    LabeledContent("Model") {
                        ModelField(
                            text: modelBinding,
                            placeholder: inheritedPrompt(global.model, below: .project) { $0 })
                    }
                    LabeledContent("Effort") {
                        EffortPicker(
                            effort: $project.effort,
                            placeholder: inheritedPrompt(global.effort, below: .project, describe: \.rawValue))
                    }
                    LabeledContent("Extra claude arguments") {
                        TextField(
                            "Extra claude arguments", text: $project.extraClaudeArgs, prompt: Text("--add-dir ../shared")
                        )
                        .labelsHidden()
                        .font(.body.monospaced())
                        .multilineTextAlignment(.trailing)
                    }
                    if !shadowedOptions.isEmpty {
                        extraArgsWarning
                    }
                    Stepper(value: $project.maxParallel, in: 1...16) {
                        LabeledContent("Max parallel sessions", value: "\(project.maxParallel)")
                    }
                    Toggle("Disable all skills and commands", isOn: $project.disableSlashCommands)
                        .help(
                            "Starts and resumes sessions with claude --disable-slash-commands. Workflow steps need "
                                + "skills, so none are sent or required while this is on.")
                }

                Section {
                    let global = model.settingLayers(feature: nil, projectId: nil)
                    LabeledContent("Subagents") {
                        SubagentPolicyField(
                            policy: project.subagents,
                            placeholder: inheritedPrompt(global.subagents, below: .project, describe: \.summary),
                            live: true, knownTypes: { knownTypes }
                        ) { project.subagents = $0 }
                    }
                    LabeledContent("Main agent") {
                        HStack(spacing: 4) {
                            TextField("Main agent", text: mainAgentBinding, prompt: Text("None"))
                                .labelsHidden()
                                .font(.body.monospaced())
                                .multilineTextAlignment(.trailing)
                            Menu {
                                Button("None") { project.mainAgent = nil }
                                Divider()
                                ForEach(knownTypes, id: \.self) { type in
                                    Button(type) { project.mainAgent = type }
                                }
                            } label: {
                                Image(systemName: "chevron.up.chevron.down")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help("Pick an agent the whole session runs as (claude --agent)")
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Custom agents")
                        SheetTextEditor(text: $project.customAgents, minHeight: 90)
                        if let customAgentsError {
                            Label(customAgentsError, systemImage: "xmark.octagon.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } header: {
                    Text("Subagents")
                } footer: {
                    Text(
                        "Custom agents are passed to every session with claude --agents, as a JSON object: "
                            + "{\"reviewer\": {\"description\": \"…\", \"prompt\": \"…\"}}. The main agent "
                            + "(claude --agent) runs the whole session as that agent. Features and bulk Execute can "
                            + "override the subagent policy; the agents apply to all of the project's sessions."
                    )
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                }

                Section {
                    ProjectStepsEditor(steps: $project.workflowSteps)
                        .disabled(project.disableSlashCommands)
                    Toggle("Require the before-review steps for Review", isOn: $project.enforceSteps)
                        .disabled(project.disableSlashCommands)
                } header: {
                    Text("Workflow Steps")
                } footer: {
                    Text(
                        project.disableSlashCommands
                            ? "Not used while skills and commands are disabled."
                            : "Skills or slash commands every session is told to run, and to log when done. Each "
                                + "feature can skip them or add its own."
                    )
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                }

                Section {
                    Picker("Merge method", selection: $project.mergeMethod) {
                        Text(repoDefaultTitle).tag(MergeMethod?.none)
                        ForEach(offeredMethods, id: \.self) { method in
                            Text(method.title).tag(MergeMethod?.some(method))
                        }
                    }
                    Toggle("Delete the branch on GitHub after merging", isOn: $project.mergeDeletesBranch)
                        .help("gh pr merge --delete-branch. The local branch stays in the feature's worktree until worktree cleanup.")
                } header: {
                    Text("Merging")
                } footer: {
                    Text("The defaults Merge starts with. Merging always asks first, and only you can merge: sessions can't.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Picker("Done when", selection: $project.doneKind) {
                        ForEach(DoneKind.allCases, id: \.self) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    SheetTextEditor(text: $project.doneChecklist, minHeight: 110)
                } header: {
                    HStack {
                        Text("Definition of Done")
                        Spacer()
                        Button("Reset to Default") { project.doneChecklist = Project.defaultDoneChecklist }
                            .buttonStyle(.link)
                            .disabled(project.doneChecklist == Project.defaultDoneChecklist)
                    }
                } footer: {
                    Text("Every session sees this checklist. \(footer)")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            SheetButtons {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    model.updateProject(project)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(project.name.trimmingCharacters(in: .whitespaces).isEmpty || customAgentsError != nil)
                .help(customAgentsError.map { "Fix the custom agents first: \($0)" } ?? "")
            }
        }
        .frame(width: 540, height: 760)
        .task {
            discoveredAgents = model.discoveredAgents(repoPath: project.repoPath)
            guard let id = project.id else { return }
            repoSettings = await model.repoMergeSettings(projectId: id)
        }
    }

    /// The methods the repo allows (all of them until `gh repo view` answers), plus the one already chosen.
    private var offeredMethods: [MergeMethod] {
        let allowed = repoSettings?.allowedMethods ?? MergeMethod.preferenceOrder
        return MergeMethod.preferenceOrder.filter { allowed.contains($0) || $0 == project.mergeMethod }
    }

    /// "Repository default (Squash and merge)" once `gh repo view` answered.
    private var repoDefaultTitle: String {
        guard let first = repoSettings?.allowedMethods.first else { return "Repository default" }
        return "Repository default (\(first.title))"
    }

    /// The project's model as text: empty when unset.
    private var modelBinding: Binding<String> {
        Binding(get: { project.model ?? "" }, set: { project.model = $0 })
    }

    /// The main agent as text: empty when unset.
    private var mainAgentBinding: Binding<String> {
        Binding(get: { project.mainAgent ?? "" }, set: { project.mainAgent = $0.isEmpty ? nil : $0 })
    }

    /// The agent types to offer: Claude's, the custom agents being edited, and the user's and repo's agent files.
    private var knownTypes: [String] {
        AgentCatalog.knownTypes(project: project, discovered: discoveredAgents)
    }

    /// Why the custom agents can't be saved (the JSON parse error, or what's missing), or nil if they can.
    private var customAgentsError: String? {
        do {
            try CustomAgents.validate(project.customAgents)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// `--model` / `--effort` typed into the extra args.
    private var shadowedOptions: [String] {
        ClaudeOptions.settingOptions.filter { ClaudeOptions.contains($0, in: project.extraClaudeArgs) }
    }

    /// The extra args' `--model` / `--effort` are dropped whenever the matching setting is set anywhere, so offer to
    /// move them into the settings.
    private var extraArgsWarning: some View {
        let list = shadowedOptions.joined(separator: " and ")
        return HStack(alignment: .firstTextBaseline) {
            Label(
                "The extra arguments' \(list) is dropped whenever the matching setting is set (here, on the feature, for a batch or in Settings).",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .foregroundStyle(Theme.warning)
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Move to Settings") { moveOptionsToSettings() }
                .controlSize(.small)
                .help("Move \(list) from the extra arguments into the Model and Effort settings")
        }
    }

    /// Moves a `--model` and a valid `--effort` out of the extra args into the fields.
    private func moveOptionsToSettings() {
        let model = ClaudeOptions.extract("--model", fromExtraArgs: project.extraClaudeArgs)
        if model.value != nil {
            project.model = model.value
            project.extraClaudeArgs = model.remaining
        }
        let effort = ClaudeOptions.extract("--effort", fromExtraArgs: project.extraClaudeArgs)
        if let level = (try? ClaudeEffort.parse(effort.value)) ?? nil {
            project.effort = level
            project.extraClaudeArgs = effort.remaining
        }
    }

    private var footer: String {
        switch project.doneKind {
        case .pr: "Features can't move to Review or Done until a PR URL is recorded."
        case .commit: "Features can't move to Review or Done until a branch is recorded."
        case .manual: "Foreman doesn't check anything; you decide."
        }
    }
}
