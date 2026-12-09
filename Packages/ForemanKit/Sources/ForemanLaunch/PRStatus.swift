import Foundation
import ForemanStore

public protocol PRStatusChecker: Sendable {
    /// The PR's state, via `gh pr view <url> --json state`.
    func state(of prUrl: String) async throws -> PRState
}

/// What a finished process printed.
public struct ProcessOutput: Sendable, Hashable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public init(status: Int32, stdout: String, stderr: String) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum PRCheckError: Error, Sendable, Equatable, LocalizedError {
    /// `gh` exited non-zero (not installed, not logged in, no such PR…).
    case ghFailed(url: String, status: Int32, message: String)
    /// `gh` printed something that isn't `{"state": "OPEN|MERGED|CLOSED"}`.
    case unexpectedOutput(url: String, output: String)

    public var errorDescription: String? {
        switch self {
        case .ghFailed(let url, let status, let message):
            "gh pr view \(url) failed (\(status)): \(message.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .unexpectedOutput(let url, let output):
            "gh pr view \(url) printed something unexpected: \(output.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
    }
}

/// Runs the `gh` CLI (found on the login shell's PATH).
public struct GitHubCLIStatusChecker: PRStatusChecker {
    /// Runs a shell command line and returns what it printed.
    public typealias ShellRunner = @Sendable (String) async throws -> ProcessOutput

    private let runShell: ShellRunner

    public init() {
        self.runShell = Self.loginShell
    }

    /// With a custom runner (tests).
    public init(runShell: @escaping ShellRunner) {
        self.runShell = runShell
    }

    public func state(of prUrl: String) async throws -> PRState {
        let output = try await runShell(Self.commandLine(prUrl: prUrl))
        guard output.status == 0 else {
            throw PRCheckError.ghFailed(url: prUrl, status: output.status, message: output.stderr)
        }
        return try Self.parse(output.stdout, url: prUrl)
    }

    /// `gh pr view '<url>' --json state`.
    public static func commandLine(prUrl: String) -> String {
        "gh pr view \(ClaudeCommand.shellQuote(prUrl)) --json state"
    }

    /// Reads `{"state":"MERGED"}` (a login shell may print other lines first, so the last JSON line wins).
    public static func parse(_ stdout: String, url: String) throws(PRCheckError) -> PRState {
        struct Reply: Decodable { var state: String }
        let lines = stdout.split(whereSeparator: \.isNewline).reversed()
        for line in lines where line.trimmingCharacters(in: .whitespaces).hasPrefix("{") {
            if let reply = try? JSONDecoder().decode(Reply.self, from: Data(line.utf8)),
                let state = PRState(rawValue: reply.state.lowercased())
            {
                return state
            }
        }
        throw .unexpectedOutput(url: url, output: stdout)
    }

    /// `/bin/zsh -lc <command>`, so PATH matches the user's shell.
    @Sendable public static func loginShell(_ command: String) async throws -> ProcessOutput {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-lc", command]
                process.standardInput = FileHandle.nullDevice
                let out = Pipe()
                let err = Pipe()
                process.standardOutput = out
                process.standardError = err
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                // Drain stderr concurrently so a chatty process can't fill its pipe and block.
                let group = DispatchGroup()
                nonisolated(unsafe) var errData = Data()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    errData = err.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()
                continuation.resume(
                    returning: ProcessOutput(
                        status: process.terminationStatus,
                        stdout: String(decoding: outData, as: UTF8.self),
                        stderr: String(decoding: errData, as: UTF8.self)))
            }
        }
    }
}
