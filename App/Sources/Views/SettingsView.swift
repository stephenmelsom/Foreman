import AppKit
import ForemanLaunch
import ForemanStore
import SwiftUI
import UserNotifications

/// The Settings window: the default model, where sessions run, how often Foreman polls, where the database lives, and
/// which events post notifications.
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

            PollingSettings()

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

/// How often each background loop polls (`RefreshSettings`). The coordinator reads them at every tick, so a change
/// applies within a second.
private struct PollingSettings: View {
    var body: some View {
        Section {
            PollingIntervalField(loop: .prs, title: "Pull requests", inMinutes: true)
            PollingIntervalField(loop: .liveness, title: "Sessions and queue", inMinutes: false)
            PollingIntervalField(loop: .usage, title: "Usage and cost", inMinutes: false)
            PollingIntervalField(loop: .merges, title: "Merges in progress", inMinutes: false)
            HStack {
                Spacer()
                Button("Restore Defaults") { RefreshSettings.restoreDefaults() }
            }
        } header: {
            Text("Polling")
        } footer: {
            Text(
                "Pull requests: checks, reviews, conflicts and merges, through gh; shorter intervals use more of your GitHub API quota. Sessions and queue: when a session ends and a queued feature can start. Usage and cost: read from the transcripts. Merges in progress: a PR merged from Foreman that GitHub hasn't reported merged yet. Feature ▸ Check Pull Requests Now (⇧⌘R) polls the pull requests at once."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One loop's interval: a number field and stepper, in minutes or seconds, stored in seconds and kept in its range.
private struct PollingIntervalField: View {
    let loop: RefreshLoop
    let title: String
    let inMinutes: Bool
    @AppStorage private var stored: Int

    init(loop: RefreshLoop, title: String, inMinutes: Bool) {
        self.loop = loop
        self.title = title
        self.inMinutes = inMinutes
        _stored = AppStorage(wrappedValue: 0, RefreshSettings.key(loop))
    }

    private var scale: Int { inMinutes ? 60 : 1 }

    private var range: ClosedRange<Int> {
        let seconds = RefreshSettings.range(loop)
        return (seconds.lowerBound / scale)...(seconds.upperBound / scale)
    }

    private var value: Binding<Int> {
        Binding(
            get: { RefreshSettings.seconds(loop, stored: stored) / scale },
            // Clamp in the field's own unit first: a huge number of minutes would overflow when made seconds.
            set: { stored = min(max($0, range.lowerBound), range.upperBound) * scale })
    }

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, value: value, format: .number)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 56)
                Stepper(title, value: value, in: range)
                    .labelsHidden()
                Text(unit)
                    .foregroundStyle(.secondary)
                    .frame(width: 56, alignment: .leading)
            }
        }
        .help("Default: \(RefreshSettings.defaultSeconds(loop) / scale) \(inMinutes ? "min" : "s"). Range: \(range.lowerBound)–\(range.upperBound).")
    }

    private var unit: String {
        let count = value.wrappedValue
        if inMinutes { return count == 1 ? "minute" : "minutes" }
        return count == 1 ? "second" : "seconds"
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
