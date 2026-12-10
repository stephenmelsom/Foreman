import ForemanStore
import Foundation

/// One terminal to open: a tab in Ghostty that types `commandLine` into the user's login shell.
public struct LaunchSpec: Sendable, Hashable {
    public var featureId: Int64
    /// Tab title, e.g. `#12 Add dark mode` (no control or format characters).
    public var tabTitle: String
    /// Directory the shell starts in (the repo, or the run's worktree for Resume).
    public var workingDirectory: String
    /// The full shell line typed into the terminal (without the trailing newline), every argument quoted, with no
    /// control or format characters (see `ClaudeCommand.sanitize`). It sets `environment` itself, through `env`.
    public var commandLine: String
    /// The session's variables: `FOREMAN_FEATURE_ID`, `FOREMAN_SESSION_ID` and `FOREMAN_DB`. Informational: the
    /// command line sets them on claude only (`env …`); the terminal doesn't get them.
    public var environment: [String: String]
    /// The `--model` / `--effort` on the command line (the model sanitized), and the subagent policy its options
    /// apply; unset ones aren't passed. Recorded on the `Run`.
    public var settings: SessionSettings

    public init(
        featureId: Int64, tabTitle: String, workingDirectory: String, commandLine: String, environment: [String: String],
        settings: SessionSettings = .none
    ) {
        self.featureId = featureId
        self.tabTitle = tabTitle
        self.workingDirectory = workingDirectory
        self.commandLine = commandLine
        self.environment = environment
        self.settings = settings
    }
}
