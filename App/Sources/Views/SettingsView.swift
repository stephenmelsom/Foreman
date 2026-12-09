import AppKit
import ForemanStore
import SwiftUI

/// The Settings window: the default model and where the database lives.
struct SettingsView: View {
    let databasePath: String
    let configuration: AppConfiguration?

    @AppStorage(AppSettings.defaultModelKey) private var defaultModel = ""
    @AppStorage(AppSettings.defaultEffortKey) private var defaultEffort = ""

    private var effortBinding: Binding<ClaudeEffort?> {
        Binding(
            get: { (try? ClaudeEffort.parse(defaultEffort)) ?? nil },
            set: { defaultEffort = $0?.rawValue ?? "" })
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Default model") {
                    ModelField(text: $defaultModel, placeholder: "Claude's default")
                        .frame(maxWidth: 260)
                }
                LabeledContent("Default effort") {
                    EffortPicker(effort: effortBinding, placeholder: "Claude's default")
                }
            } footer: {
                Text("The --model and --effort of every session Execute starts, unless its project, batch or feature sets them. Blank: claude's own default.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LabeledContent("Database") {
                VStack(alignment: .trailing, spacing: 6) {
                    Text(databasePath)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: databasePath)])
                    }
                }
            }
            Text("Set FOREMAN_DB to use another database. Claude sessions started by Execute get the same path.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let configuration, configuration.useFakes {
                LabeledContent("Debug") {
                    Text("Fake launcher and PR checker")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }
}
