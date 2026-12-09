import ForemanLaunch
import ForemanStore
import SwiftUI

/// What each subagent policy enforces, for captions and help.
enum SubagentPolicyText {
    static func enforcement(_ policy: SubagentPolicy) -> String? {
        if policy.deniesAll { return "Enforced: the session has no Agent tool (--disallowedTools Agent)." }
        guard policy.mode == .only else { return nil }
        return "Enforced for Claude's built-in agents, the project's custom agents and those in ~/.claude/agents or "
            + "the repo's .claude/agents: the others are denied. Agents Foreman can't see (from plugins) are only "
            + "advised against, through the system prompt."
    }

    /// `subagents off`, `subagents: Explore, Plan`; nil for unset.
    static func short(_ policy: SubagentPolicy?) -> String? {
        guard let policy else { return nil }
        switch policy.mode {
        case .allowed: return "subagents allowed"
        case .off: return "subagents off"
        case .only: return policy.types.isEmpty ? "subagents off" : "subagents: " + policy.types.joined(separator: ", ")
        }
    }
}

/// A subagent policy setting: unset ("inherit", described by `placeholder`), Allowed, Off or Only these types, with
/// a field for the types and a menu of the known ones.
///
/// `live`: every edit of the types is passed on at once (a sheet's local copy). Otherwise, like `CommittingTextField`,
/// on Return, focus loss, a 1 s pause or disappearing (a stored record).
struct SubagentPolicyField: View {
    let policy: SubagentPolicy?
    let placeholder: String
    var live = false
    /// The types to offer, read only while "Only these types" is picked.
    let knownTypes: () -> [String]
    let onChange: (SubagentPolicy?) -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Picker("Subagents", selection: modeBinding) {
                Text("Default: \(placeholder)").tag(SubagentPolicy.Mode?.none)
                Divider()
                ForEach(SubagentPolicy.Mode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(SubagentPolicy.Mode?.some(mode))
                }
            }
            .labelsHidden()
            .fixedSize()
            if let policy, policy.mode == .only {
                SubagentTypesField(types: policy.types, live: live, knownTypes: knownTypes()) { types in
                    onChange(.only(types))
                }
            }
            if let policy, let text = SubagentPolicyText.enforcement(policy) {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var modeBinding: Binding<SubagentPolicy.Mode?> {
        Binding(
            get: { policy?.mode },
            set: { mode in
                guard let mode else { return onChange(nil) }
                guard mode != policy?.mode else { return }
                onChange(SubagentPolicy(mode: mode, types: mode == .only ? policy?.types ?? [] : []))
            })
    }
}

/// The comma-separated types of an "Only these types" policy, with a menu that adds or removes a known type.
private struct SubagentTypesField: View {
    let types: [String]
    let live: Bool
    let knownTypes: [String]
    let onCommit: ([String]) -> Void

    @State private var text: String
    @FocusState private var isFocused: Bool

    init(types: [String], live: Bool, knownTypes: [String], onCommit: @escaping ([String]) -> Void) {
        self.types = types
        self.live = live
        self.knownTypes = knownTypes
        self.onCommit = onCommit
        _text = State(initialValue: types.joined(separator: ", "))
    }

    var body: some View {
        HStack(spacing: 4) {
            TextField("Allowed types", text: $text, prompt: Text("Explore, Plan"))
                .labelsHidden()
                .font(.body.monospaced())
                .multilineTextAlignment(.trailing)
                .focused($isFocused)
                .onSubmit(commit)
                .onChange(of: text) { _, _ in if live { commit() } }
                .onChange(of: isFocused) { _, focused in if !focused { commit() } }
                .task(id: text) {
                    guard !live else { return }
                    try? await Task.sleep(for: .seconds(1))
                    if !Task.isCancelled { commit() }
                }
                .onDisappear(perform: commit)
                // A change from elsewhere (the menu, a reload) shows here, unless it's what the text already says.
                .onChange(of: types) { _, new in
                    if SubagentPolicy.parseTypes(text) != new { text = new.joined(separator: ", ") }
                }
            Menu {
                ForEach(knownTypes, id: \.self) { type in
                    Toggle(type, isOn: membership(type))
                }
            } label: {
                Image(systemName: "plus.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Add or remove a known subagent type")
        }
    }

    private func membership(_ type: String) -> Binding<Bool> {
        Binding(
            get: { types.contains { $0.caseInsensitiveCompare(type) == .orderedSame } },
            set: { isOn in
                var new = types.filter { $0.caseInsensitiveCompare(type) != .orderedSame }
                if isOn { new.append(type) }
                text = new.joined(separator: ", ")
                onCommit(new)
            })
    }

    private func commit() {
        let parsed = SubagentPolicy.parseTypes(text)
        if parsed != types { onCommit(parsed) }
    }
}
