import AppKit
import ForemanLaunch
import ForemanStore
import SwiftUI
import UserNotifications

/// The Settings window: the default model, where sessions run, where the database lives, and which events post
/// notifications.
struct SettingsView: View {
    let databasePath: String
    let configuration: AppConfiguration?

    @AppStorage(LauncherSettings.kindKey) private var kind = LauncherSettings.kind().rawValue
    @AppStorage(LauncherSettings.tabPerSessionKey) private var tabPerSession = false
    @AppStorage(AppSettings.defaultModelKey) private var defaultModel = ""
    @AppStorage(AppSettings.defaultEffortKey) private var defaultEffort = ""
    @AppStorage(AppSettings.defaultSubagentsKey) private var defaultSubagents = ""
    @AppStorage(MenuBarSettings.enabledKey) private var showsMenuBarExtra = true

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
                LabeledContent("Default subagents") {
                    SubagentPolicyField(
                        policy: (try? SubagentPolicy.parse(defaultSubagents)) ?? nil, placeholder: "Allowed", live: true,
                        knownTypes: {
                            AgentCatalog.knownTypes(project: nil, discovered: AgentCatalog.discover(repoPath: nil))
                        }
                    ) { defaultSubagents = $0?.storageValue ?? "" }
                }
            } footer: {
                Text("The --model, --effort and subagent policy of every session Execute starts, unless its project, batch or feature sets them. Blank: claude's own default.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Sessions") {
                Picker("Run sessions in", selection: $kind) {
                    ForEach(LauncherKind.allCases, id: \.self) { kind in
                        Text(kind.title).tag(kind.rawValue)
                    }
                }
                if kind == LauncherKind.tmux.rawValue {
                    Toggle("Open a tab per session on Execute", isOn: $tabPerSession)
                    Text(
                        "Sessions run detached in tmux, so closing Ghostty doesn't stop them. Focus shows the selected session in one Ghostty tab"
                            + (tabPerSession ? ", and Execute also opens a tab for each new session." : ", whatever the number of sessions.")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if LauncherSettings.tmuxExecutable == nil {
                        Label(
                            "tmux isn't installed, so Execute will fail. Install it with `brew install tmux` and relaunch Foreman, or choose Ghostty tabs.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.callout)
                        .foregroundStyle(.orange)
                    }
                } else {
                    Text("Each session is a Ghostty tab: closing the tab or quitting Ghostty ends it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("Sessions already running stay where they started until they end.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Menu Bar") {
                Toggle("Show Foreman in the menu bar", isOn: $showsMenuBarExtra)
                Text(
                    showsMenuBarExtra
                        ? "Closing the window keeps Foreman running, so sessions and pull requests are still watched. Quit from the menu bar or with ⌘Q."
                        : "Closing the window quits Foreman."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Section("Database") {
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
            }
            if let configuration, configuration.useFakes {
                LabeledContent("Debug") {
                    Text("Fake launcher and PR checker")
                        .foregroundStyle(.secondary)
                }
            }
            NotificationSettings(postsNotifications: configuration?.postNotifications ?? false)
        }
        .formStyle(.grouped)
        // The grouped Form scrolls on its own, so give it a bounded, resizable height. Sizing the window to the
        // whole Form (fixedSize) made it taller than the screen once the sections outgrew it, with no way to scroll.
        .frame(width: 520)
        .frame(minHeight: 320, idealHeight: 640, maxHeight: .infinity)
    }
}

/// One toggle per `NotificationKind`, plus a hint when macOS has notifications for Foreman turned off.
private struct NotificationSettings: View {
    let postsNotifications: Bool
    @State private var denied = false

    var body: some View {
        Section {
            ForEach(NotificationKind.allCases) { kind in
                NotificationToggle(kind: kind)
            }
            if denied {
                LabeledContent {
                    Button("Open System Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                } label: {
                    Text("Notifications for Foreman are turned off in System Settings.")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Notify Me When")
        } footer: {
            Text("Clicking a notification opens its feature.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .task {
            guard postsNotifications else { return }
            denied = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
        }
    }
}

private struct NotificationToggle: View {
    let kind: NotificationKind
    @AppStorage private var isOn: Bool

    init(kind: NotificationKind) {
        self.kind = kind
        _isOn = AppStorage(wrappedValue: true, kind.defaultsKey)
    }

    var body: some View {
        Toggle(kind.settingsTitle, isOn: $isOn)
    }
}
