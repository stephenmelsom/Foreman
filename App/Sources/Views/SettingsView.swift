import AppKit
import SwiftUI

/// The Settings window: where the database lives.
struct SettingsView: View {
    let databasePath: String
    let configuration: AppConfiguration?

    var body: some View {
        Form {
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
