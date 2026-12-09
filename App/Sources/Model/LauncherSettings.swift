import ForemanLaunch
import ForemanStore
import Foundation

/// Where sessions run, as chosen in Settings (stored in `UserDefaults`), and the launcher built from it.
enum LauncherSettings {
    /// `tmux` or `ghostty` (`LauncherKind`). Unset means tmux if it is installed.
    static let kindKey = "ForemanLauncher"
    /// With tmux: Execute also opens a Ghostty tab per session, as the Ghostty launcher does.
    static let tabPerSessionKey = "ForemanTabPerSession"

    /// The tmux executable, looked up once per launch.
    static let tmuxExecutable: URL? = TmuxLocator.find()

    static func kind(_ defaults: UserDefaults = .standard) -> LauncherKind {
        LauncherKind.resolve(stored: defaults.string(forKey: kindKey), tmuxInstalled: tmuxExecutable != nil)
    }

    /// `~/Library/Application Support/Foreman/tmux`: the tmux config and launch scripts.
    static var supportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Foreman/tmux", isDirectory: true)
    }

    /// Ghostty for tabs and as the tmux viewer; tmux on the database's own socket. New sessions go where Settings
    /// says at the time; existing ones stay with the launcher that started them.
    static func makeLauncher(databasePath: String) -> RoutingLauncher {
        let ghostty = GhosttyLauncher()
        let tmux = TmuxLauncher(
            executable: tmuxExecutable,
            socketName: TmuxLauncher.socketName(databasePath: databasePath, defaultPath: DatabaseLocation.defaultPath),
            supportDirectory: supportDirectory, viewer: ghostty,
            tabPerSession: { UserDefaults.standard.bool(forKey: tabPerSessionKey) })
        return RoutingLauncher(tmux: tmux, ghostty: ghostty, kind: { kind() })
    }
}
