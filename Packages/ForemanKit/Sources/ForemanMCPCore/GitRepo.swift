import Foundation

/// Runs `git <arguments>` in a directory and returns its trimmed stdout, or nil if git failed.
/// Injectable so tests can fake repositories.
public typealias GitRunner = @Sendable (_ arguments: [String], _ directory: String) -> String?

public enum GitRepo {
    /// Runs the real `/usr/bin/git`.
    public static let system: GitRunner = { arguments, directory in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory] + arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// The main checkout of the repository containing `directory`, even from inside a linked worktree.
    ///
    /// `git rev-parse --git-common-dir` names the main repository's `.git` from any worktree; its parent is the
    /// main checkout. Anything else (a bare repo, a submodule's `.git/modules/…`) falls back to `--show-toplevel`.
    public static func mainCheckout(of directory: String, git: GitRunner) -> String? {
        if let common = git(["rev-parse", "--path-format=absolute", "--git-common-dir"], directory) {
            let url = URL(fileURLWithPath: common)
            if url.lastPathComponent == ".git" {
                return url.deletingLastPathComponent().path
            }
        }
        return git(["rev-parse", "--show-toplevel"], directory)
    }
}
