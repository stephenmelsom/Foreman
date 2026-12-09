import ForemanStore
import SwiftUI

/// Where the app keeps its own settings (not in the database: only the app launches sessions).
enum AppSettings {
    /// The global default `--model` (Settings). Blank: claude's own default.
    static let defaultModelKey = "ForemanDefaultModel"
    /// The global default `--effort` (Settings), a `ClaudeEffort` raw value. Blank: claude's own default.
    static let defaultEffortKey = "ForemanDefaultEffort"
    /// The global default subagent policy (Settings), a `SubagentPolicy.storageValue`. Blank: unset (allowed).
    static let defaultSubagentsKey = "ForemanDefaultSubagents"

    /// The global defaults, as Execute applies them.
    static func globalSettings(_ defaults: UserDefaults = .standard) -> SessionSettings {
        SessionSettings(
            model: defaults.string(forKey: defaultModelKey),
            effort: (try? ClaudeEffort.parse(defaults.string(forKey: defaultEffortKey))) ?? nil,
            subagents: (try? SubagentPolicy.parse(defaults.string(forKey: defaultSubagentsKey))) ?? nil)
    }
}

/// What an unset setting falls back to, for its placeholder: `"<level> (<value>)"`, or claude's own default.
func inheritedPrompt<Value>(_ layers: SettingLayers<Value>, below level: SettingLevel, describe: (Value) -> String)
    -> String
{
    guard let inherited = layers.inherited(below: level) else { return "Claude's default" }
    return "\(inherited.level.title) (\(describe(inherited.value)))"
}

/// A model setting: free text (an alias or a full model id) with a menu of the common aliases. Empty means "inherit",
/// and the placeholder says what that is.
struct ModelField: View {
    @Binding var text: String
    /// Shown while the field is empty, e.g. "Project default (sonnet)".
    let placeholder: String
    /// Called after a menu pick (text fields commit on their own terms).
    var onPick: () -> Void = {}

    var body: some View {
        HStack(spacing: 4) {
            TextField("Model", text: $text, prompt: Text(placeholder))
                .labelsHidden()
                .font(.body.monospaced())
                .multilineTextAlignment(.trailing)
            Menu {
                Button("Default: \(placeholder)") { pick("") }
                Divider()
                ForEach(ClaudeModel.aliases, id: \.self) { alias in
                    Button(alias) { pick(alias) }
                }
            } label: {
                Image(systemName: "chevron.up.chevron.down")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Pick a model alias, or type a full model id")
        }
    }

    private func pick(_ value: String) {
        text = value
        onPick()
    }
}

/// An effort setting: unset ("inherit", described by `placeholder`) or one of `ClaudeEffort`'s levels.
struct EffortPicker: View {
    @Binding var effort: ClaudeEffort?
    let placeholder: String

    var body: some View {
        Picker("Effort", selection: $effort) {
            Text("Default: \(placeholder)").tag(ClaudeEffort?.none)
            Divider()
            ForEach(ClaudeEffort.allCases, id: \.self) { level in
                Text(level.rawValue).tag(ClaudeEffort?.some(level))
            }
        }
        .labelsHidden()
        .fixedSize()
    }
}

/// A model field over a stored value, saved like `CommittingTextField`: on Return, focus loss, a menu pick, a 1 s
/// pause or disappearing.
struct CommittingModelField: View {
    let stored: String
    let placeholder: String
    let onCommit: (String) -> Void

    @State private var draft: EditDraft
    @FocusState private var isFocused: Bool

    init(stored: String, placeholder: String, onCommit: @escaping (String) -> Void) {
        self.stored = stored
        self.placeholder = placeholder
        self.onCommit = onCommit
        _draft = State(initialValue: EditDraft(stored))
    }

    var body: some View {
        ModelField(text: $draft.text, placeholder: placeholder, onPick: commit)
            .focused($isFocused)
            .onSubmit(commit)
            .onAppear { draft.storedValueChanged(to: stored) }
            .onChange(of: stored) { _, new in draft.storedValueChanged(to: new) }
            .onChange(of: isFocused) { _, focused in if !focused { commit() } }
            .task(id: draft.text) {
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { commit() }
            }
            .onDisappear(perform: commit)
    }

    private func commit() {
        draft.commit(stored: stored, save: onCommit)
    }
}
