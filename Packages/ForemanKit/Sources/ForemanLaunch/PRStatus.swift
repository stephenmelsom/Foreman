import Foundation
import ForemanStore

public protocol PRStatusChecker: Sendable {
    /// The PR's state, checks, review decision, mergeability and base branch, via
    /// `gh pr view <url> --json state,statusCheckRollup,reviewDecision,mergeable,baseRefName`.
    func status(of prUrl: String) async throws -> PRStatus
}

/// What one look at a pull request found.
public struct PRStatus: Sendable, Hashable {
    public var state: PRState
    /// The checks rollup, the review decision and whether it conflicts with its base (nil while GitHub says
    /// `UNKNOWN`, which is common right after a push).
    public var signals: PRSignals
    /// The names of the checks that failed (`Workflow / job` for Actions, the context for commit statuses), in `gh`'s
    /// order. Empty unless `signals.checks` is `.failing`.
    public var failingChecks: [String]
    /// The branch the PR merges into (`baseRefName`). Nil: `gh` didn't say.
    public var baseBranch: String?

    public init(
        state: PRState, signals: PRSignals = PRSignals(), failingChecks: [String] = [], baseBranch: String? = nil
    ) {
        self.state = state
        self.signals = signals
        self.failingChecks = failingChecks
        self.baseBranch = baseBranch
    }

    public init(
        state: PRState, checks: PRCheckState?, reviewDecision: PRReviewDecision? = nil, conflicting: Bool? = nil,
        failingChecks: [String] = [], baseBranch: String? = nil
    ) {
        self.init(
            state: state, signals: PRSignals(checks: checks, reviewDecision: reviewDecision, conflicting: conflicting),
            failingChecks: failingChecks, baseBranch: baseBranch)
    }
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
    /// `gh` printed something that isn't `{"state": "OPEN|MERGED|CLOSED", …}`.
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

    /// Runs `gh` through the login shell; a call taking longer than `timeout` is stopped and throws.
    public init(timeout: Duration = GitHubCLIStatusChecker.defaultTimeout) {
        self.runShell = { command in try await Self.loginShell(command, timeout: timeout) }
    }

    /// With a custom runner (tests).
    public init(runShell: @escaping ShellRunner) {
        self.runShell = runShell
    }

    public func status(of prUrl: String) async throws -> PRStatus {
        let output = try await runShell(Self.commandLine(prUrl: prUrl))
        guard output.status == 0 else {
            throw PRCheckError.ghFailed(url: prUrl, status: output.status, message: output.stderr)
        }
        return try Self.parse(output.stdout, url: prUrl)
    }

    /// `gh pr view '<url>' --json state,statusCheckRollup,reviewDecision,mergeable,baseRefName`.
    public static func commandLine(prUrl: String) -> String {
        "gh pr view \(ClaudeCommand.shellQuote(prUrl)) --json state,statusCheckRollup,reviewDecision,mergeable,baseRefName"
    }

    /// Reads `gh`'s JSON: all of stdout, or else (a login shell may print other lines first) the last line that parses.
    public static func parse(_ stdout: String, url: String) throws(PRCheckError) -> PRStatus {
        let lines = stdout.split(whereSeparator: \.isNewline).reversed().map(Substring.init)
        for candidate in [Substring(stdout)] + lines where candidate.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
            if let reply = try? JSONDecoder().decode(Reply.self, from: Data(candidate.utf8)),
                let state = PRState(rawValue: reply.state.lowercased())
            {
                return reply.status(state: state)
            }
        }
        throw .unexpectedOutput(url: url, output: stdout)
    }

    /// `gh pr view --json state,statusCheckRollup,reviewDecision,mergeable,baseRefName`. Checks are counted the way
    /// the merge confirmation counts them (`GitHubCLIMerger.checks`).
    struct Reply: Decodable {
        var state: String
        var statusCheckRollup: [GitHubCLIMerger.RollupCheck]?
        /// `APPROVED`, `CHANGES_REQUESTED`, `REVIEW_REQUIRED`, or empty.
        var reviewDecision: String?
        /// `MERGEABLE`, `CONFLICTING` or `UNKNOWN`.
        var mergeable: String?
        var baseRefName: String?

        func status(state: PRState) -> PRStatus {
            let rollup = statusCheckRollup ?? []
            let checks = GitHubCLIMerger.checks(rollup)
            var failing: [String] = []
            for check in rollup where GitHubCLIMerger.outcome(check) == .failed && !failing.contains(check.qualifiedName) {
                failing.append(check.qualifiedName)
            }
            let review = reviewDecision.flatMap { PRReviewDecision(rawValue: $0.uppercased()) }
            let conflicting: Bool? =
                switch mergeable.flatMap({ PRMergeable(rawValue: $0.uppercased()) }) {
                case .conflicting: true
                case .mergeable: false
                case .unknown, nil: nil
                }
            let base = baseRefName.flatMap { $0.isEmpty ? nil : $0 }
            return PRStatus(
                state: state, checks: checks.rollup, reviewDecision: review, conflicting: conflicting,
                failingChecks: failing, baseBranch: base)
        }
    }

    /// How long one `gh` call may take before it's stopped (`ProcessTimedOut`).
    public static let defaultTimeout: Duration = .seconds(20)

    /// `/bin/zsh -lc <command>`, so PATH matches the user's shell, stopped after `defaultTimeout`.
    @Sendable public static func loginShell(_ command: String) async throws -> ProcessOutput {
        try await loginShell(command, timeout: defaultTimeout)
    }

    /// `/bin/zsh -lc <command>`, stopped after `timeout` (throws `ProcessTimedOut`).
    public static func loginShell(_ command: String, timeout: Duration) async throws -> ProcessOutput {
        try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/zsh"), arguments: ["-lc", command], timeout: timeout)
    }
}
