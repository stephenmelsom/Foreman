import Foundation

/// One terminal to open: a tab in Ghostty that types `commandLine` into the user's login shell.
public struct LaunchSpec: Sendable, Hashable {
    public var featureId: Int64
    /// Tab title, e.g. `#12 Add dark mode`.
    public var tabTitle: String
    /// Directory the shell starts in (the repo, or the run's worktree for Resume).
    public var workingDirectory: String
    /// The full shell line typed into the terminal (without the trailing newline), every argument quoted.
    public var commandLine: String
    /// Extra environment: `FOREMAN_FEATURE_ID`, `FOREMAN_SESSION_ID` and `FOREMAN_DB`.
    public var environment: [String: String]

    public init(featureId: Int64, tabTitle: String, workingDirectory: String, commandLine: String, environment: [String: String]) {
        self.featureId = featureId
        self.tabTitle = tabTitle
        self.workingDirectory = workingDirectory
        self.commandLine = commandLine
        self.environment = environment
    }
}
