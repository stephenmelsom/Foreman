import Foundation

/// Where the shared database lives. The app and every `foreman-mcp` process must agree on it.
public enum DatabaseLocation {
    /// Environment variable that overrides the location. Execute passes it to every session it starts, and tests set it.
    public static let environmentKey = "FOREMAN_DB"

    /// `$FOREMAN_DB` if set and non-empty, otherwise `~/Library/Application Support/Foreman/foreman.db`.
    public static func path(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let override = environment[environmentKey], !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        return defaultPath
    }

    public static var defaultPath: String {
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Foreman", isDirectory: true)
        return support.appendingPathComponent("foreman.db").path
    }
}
