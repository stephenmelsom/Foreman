import Foundation
import ForemanStore

// MARK: - What gh reports

/// Whether GitHub can merge the PR's head into its base (`gh pr view --json mergeable`).
public enum PRMergeable: String, Sendable, Hashable, Codable {
    case mergeable = "MERGEABLE"
    case conflicting = "CONFLICTING"
    /// GitHub hasn't computed it yet (or the PR is closed).
    case unknown = "UNKNOWN"
}

/// GitHub's overall merge state (`gh pr view --json mergeStateStatus`).
public enum PRMergeStateStatus: String, Sendable, Hashable, Codable {
    /// The head is behind the base and the base requires it to be up to date.
    case behind = "BEHIND"
    /// Blocked by a requirement: reviews, required checks, …
    case blocked = "BLOCKED"
    case clean = "CLEAN"
    /// Merge conflicts.
    case dirty = "DIRTY"
    case draft = "DRAFT"
    case hasHooks = "HAS_HOOKS"
    case unknown = "UNKNOWN"
    /// Mergeable, but some non-required checks are failing.
    case unstable = "UNSTABLE"
}

/// The checks of the PR's head commit, counted (`statusCheckRollup`).
public struct PRChecks: Sendable, Hashable {
    public var passed: Int
    public var failed: Int
    public var pending: Int
    /// The names of the failing checks.
    public var failing: [String]

    public init(passed: Int = 0, failed: Int = 0, pending: Int = 0, failing: [String] = []) {
        self.passed = passed
        self.failed = failed
        self.pending = pending
        self.failing = failing
    }

    public var total: Int { passed + failed + pending }

    public enum State: Sendable, Hashable { case none, passing, pending, failing }

    /// Failing wins over pending, which wins over passing.
    public var state: State {
        if total == 0 { return .none }
        if failed > 0 { return .failing }
        if pending > 0 { return .pending }
        return .passing
    }

    /// `state` as a feature stores it (`Feature.prChecks`): nil without checks.
    public var rollup: PRCheckState? {
        switch state {
        case .none: nil
        case .passing: .passing
        case .pending: .pending
        case .failing: .failing
        }
    }

    public var summary: String {
        switch state {
        case .none: "No checks"
        case .passing: "\(passed) passed"
        case .pending: "\(pending) pending, \(passed) passed" + (failed > 0 ? ", \(failed) failed" : "")
        case .failing: "\(failed) failed" + (failing.isEmpty ? "" : " (\(failing.prefix(3).joined(separator: ", "))\(failing.count > 3 ? ", …" : ""))")
        }
    }
}

/// Auto-merge, as enabled on the PR (`autoMergeRequest`).
public struct PRAutoMerge: Sendable, Hashable {
    /// Nil if GitHub reported a method Foreman doesn't know.
    public var method: MergeMethod?
    public var enabledAt: Date?
    public var enabledBy: String?

    public init(method: MergeMethod?, enabledAt: Date? = nil, enabledBy: String? = nil) {
        self.method = method
        self.enabledAt = enabledAt
        self.enabledBy = enabledBy
    }
}

/// Everything the merge confirmation shows, read just before it is shown.
public struct PRMergeStatus: Sendable, Hashable {
    public var url: String
    public var number: Int
    public var title: String
    public var state: PRState
    public var isDraft: Bool
    public var baseRefName: String
    /// The head commit shown in the confirmation: the merge passes it as `--match-head-commit`.
    public var headRefOid: String
    public var mergeable: PRMergeable
    public var mergeStateStatus: PRMergeStateStatus
    public var reviewDecision: PRReviewDecision?
    public var checks: PRChecks
    public var autoMerge: PRAutoMerge?
    /// The base branch requires a merge queue: `gh pr merge` enqueues rather than merges.
    public var isMergeQueueEnabled: Bool
    public var isInMergeQueue: Bool

    public init(
        url: String, number: Int, title: String, state: PRState, isDraft: Bool = false, baseRefName: String = "main",
        headRefOid: String, mergeable: PRMergeable = .mergeable, mergeStateStatus: PRMergeStateStatus = .clean,
        reviewDecision: PRReviewDecision? = nil, checks: PRChecks = PRChecks(), autoMerge: PRAutoMerge? = nil,
        isMergeQueueEnabled: Bool = false, isInMergeQueue: Bool = false
    ) {
        self.url = url
        self.number = number
        self.title = title
        self.state = state
        self.isDraft = isDraft
        self.baseRefName = baseRefName
        self.headRefOid = headRefOid
        self.mergeable = mergeable
        self.mergeStateStatus = mergeStateStatus
        self.reviewDecision = reviewDecision
        self.checks = checks
        self.autoMerge = autoMerge
        self.isMergeQueueEnabled = isMergeQueueEnabled
        self.isInMergeQueue = isInMergeQueue
    }

    public var isConflicting: Bool { mergeable == .conflicting || mergeStateStatus == .dirty }
    public var isBehind: Bool { mergeStateStatus == .behind }
    /// The head commit, abbreviated.
    public var shortHead: String { String(headRefOid.prefix(7)) }
}

/// What the repo allows (`gh repo view --json squashMergeAllowed,mergeCommitAllowed,rebaseMergeAllowed,…`).
public struct RepoMergeSettings: Sendable, Hashable {
    /// In `MergeMethod.preferenceOrder`.
    public var allowedMethods: [MergeMethod]
    /// GitHub deletes head branches after merge on its own.
    public var deleteBranchOnMerge: Bool

    public init(allowedMethods: [MergeMethod], deleteBranchOnMerge: Bool = false) {
        self.allowedMethods = MergeMethod.preferenceOrder.filter(allowedMethods.contains)
        self.deleteBranchOnMerge = deleteBranchOnMerge
    }

    /// Every method allowed: what Foreman assumes when it couldn't ask.
    public static let unknown = RepoMergeSettings(allowedMethods: MergeMethod.allCases)

    /// `preferred` if the repo allows it, else the first method it allows.
    public func method(preferring preferred: MergeMethod?) -> MergeMethod {
        if let preferred, allowedMethods.contains(preferred) { return preferred }
        return allowedMethods.first ?? preferred ?? .squash
    }
}

/// One `gh pr merge`.
public struct MergeRequest: Sendable, Hashable {
    public var url: String
    /// Left out when the base uses a merge queue (it sets the method).
    public var method: MergeMethod?
    /// Always passed as `--match-head-commit`: the head the user saw.
    public var headRefOid: String
    public var deleteBranch: Bool
    /// `--auto`: merge once the requirements pass.
    public var auto: Bool

    public init(url: String, method: MergeMethod?, headRefOid: String, deleteBranch: Bool = false, auto: Bool = false) {
        self.url = url
        self.method = method
        self.headRefOid = headRefOid
        self.deleteBranch = deleteBranch
        self.auto = auto
    }
}

/// Where a repo's merge settings are read from.
public enum RepoReference: Sendable, Hashable {
    /// The repo a PR URL belongs to.
    case pullRequest(url: String)
    /// A local checkout (`gh repo view` run inside it).
    case checkout(path: String)
}

/// Merges pull requests, and reads what a merge needs. Only the app uses it: the MCP server has no merge tool.
public protocol PRMerger: Sendable {
    /// `gh pr view <url> --json …`, plus the merge-queue flags.
    func mergeStatus(of prUrl: String) async throws -> PRMergeStatus
    /// `gh repo view --json squashMergeAllowed,mergeCommitAllowed,rebaseMergeAllowed,deleteBranchOnMerge`.
    func repoMergeSettings(_ repo: RepoReference) async throws -> RepoMergeSettings
    /// `gh pr merge <url> [--<method>] --match-head-commit <sha> [--delete-branch] [--auto]`. Throws `MergeFailure`.
    func merge(_ request: MergeRequest) async throws
    /// `gh pr merge <url> --disable-auto`. Throws `MergeFailure`.
    func disableAutoMerge(prUrl: String) async throws
}

// MARK: - Failures

/// A merge (or disabling auto-merge) that `gh` refused, with its reason.
public struct MergeFailure: Error, Sendable, Hashable, LocalizedError {
    public enum Reason: Sendable, Hashable {
        /// New commits were pushed after the confirmation was shown (`--match-head-commit` didn't match).
        case headMoved
        case conflicts
        case checksFailing
        case reviewRequired
        case notPermitted
        case other
    }

    public var reason: Reason
    /// What `gh` printed (trimmed).
    public var message: String

    public init(reason: Reason, message: String) {
        self.reason = reason
        self.message = message
    }

    /// Reads `gh`'s stderr.
    public init(ghMessage: String) {
        let message = ghMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(reason: Self.classify(message), message: message.isEmpty ? "gh exited without saying why." : message)
    }

    static func classify(_ message: String) -> Reason {
        let text = message.lowercased()
        func has(_ needles: String...) -> Bool { needles.contains { text.contains($0) } }
        if has("head branch was modified", "head sha", "expected head", "match-head-commit", "head commit") {
            return .headMoved
        }
        if has("conflict", "cannot be cleanly created", "not up to date", "is behind") { return .conflicts }
        if has("permission", "not authorized", "forbidden", "must have admin", "must have write") { return .notPermitted }
        if has("status check", "checks", "failing", "base branch policy") { return .checksFailing }
        if has("review", "approv") { return .reviewRequired }
        return .other
    }

    public var errorDescription: String? {
        switch reason {
        case .headMoved:
            "New commits were pushed to the PR after you confirmed, so nothing was merged. Review them and merge again.\n\n\(message)"
        default: message
        }
    }

    /// What to tell a session whose PR conflicts with `base`.
    public static func conflictsNote(base: String) -> String { "Rebase onto \(base) and resolve conflicts" }

    /// A Send Back note for this failure, for the user to edit. Empty when there is nothing to suggest.
    public func sendBackNote(base: String) -> String {
        switch reason {
        case .conflicts: Self.conflictsNote(base: base)
        case .checksFailing: "Fix the failing checks"
        case .reviewRequired: "Address the review comments"
        case .headMoved, .notPermitted, .other: ""
        }
    }
}

// MARK: - gh

/// `PRMerger` through the `gh` CLI (found on the login shell's PATH).
///
/// Every command runs from `/`, outside any checkout: `--delete-branch` then deletes the remote branch only, and the
/// local branch (checked out in the feature's worktree) is left to worktree cleanup.
public struct GitHubCLIMerger: PRMerger {
    public typealias ShellRunner = GitHubCLIStatusChecker.ShellRunner

    private let runShell: ShellRunner

    /// A merge may wait on GitHub for a while.
    public static let defaultTimeout: Duration = .seconds(60)

    public init(timeout: Duration = GitHubCLIMerger.defaultTimeout) {
        self.runShell = { command in try await GitHubCLIStatusChecker.loginShell(command, timeout: timeout) }
    }

    /// With a custom runner (tests).
    public init(runShell: @escaping ShellRunner) {
        self.runShell = runShell
    }

    public func mergeStatus(of prUrl: String) async throws -> PRMergeStatus {
        async let viewed = runShell(Self.viewCommand(prUrl: prUrl))
        async let queue = runShell(Self.mergeQueueCommand(prUrl: prUrl))
        let output = try await viewed
        guard output.status == 0 else {
            throw PRCheckError.ghFailed(url: prUrl, status: output.status, message: output.stderr)
        }
        var status = try Self.parseStatus(output.stdout, url: prUrl)
        // Not every GitHub has these fields: without them, assume no merge queue.
        if let queueOutput = try? await queue, queueOutput.status == 0,
            let flags = Self.parseMergeQueue(queueOutput.stdout)
        {
            status.isMergeQueueEnabled = flags.enabled
            status.isInMergeQueue = flags.inQueue
        }
        return status
    }

    public func repoMergeSettings(_ repo: RepoReference) async throws -> RepoMergeSettings {
        let output = try await runShell(Self.repoCommand(repo))
        guard output.status == 0 else {
            throw PRCheckError.ghFailed(url: Self.describe(repo), status: output.status, message: output.stderr)
        }
        return try Self.parseRepoSettings(output.stdout, url: Self.describe(repo))
    }

    public func merge(_ request: MergeRequest) async throws {
        let output = try await runShell(try Self.mergeCommand(request))
        guard output.status == 0 else { throw MergeFailure(ghMessage: output.stderr + output.stdout) }
    }

    public func disableAutoMerge(prUrl: String) async throws {
        let output = try await runShell(Self.disableAutoCommand(prUrl: prUrl))
        guard output.status == 0 else { throw MergeFailure(ghMessage: output.stderr + output.stdout) }
    }

    // MARK: Command lines

    static let viewFields = [
        "title", "number", "url", "state", "isDraft", "baseRefName", "headRefOid", "mergeable", "mergeStateStatus",
        "reviewDecision", "statusCheckRollup", "autoMergeRequest",
    ]

    /// `gh pr view '<url>' --json title,…`.
    public static func viewCommand(prUrl: String) -> String {
        "cd / && gh pr view \(ClaudeCommand.shellQuote(prUrl)) --json \(viewFields.joined(separator: ","))"
    }

    static let mergeQueueQuery =
        "query($url: URI!) { resource(url: $url) { ... on PullRequest { isMergeQueueEnabled isInMergeQueue } } }"

    /// `gh pr view --json` has no merge-queue fields, so they come from GraphQL.
    public static func mergeQueueCommand(prUrl: String) -> String {
        "cd / && gh api graphql -f query=\(ClaudeCommand.shellQuote(mergeQueueQuery)) -f url=\(ClaudeCommand.shellQuote(prUrl))"
    }

    static let repoFields = "squashMergeAllowed,mergeCommitAllowed,rebaseMergeAllowed,deleteBranchOnMerge"

    public static func repoCommand(_ repo: RepoReference) -> String {
        switch repo {
        case .pullRequest(let url):
            "cd / && gh repo view \(ClaudeCommand.shellQuote(repoURL(ofPullRequest: url) ?? url)) --json \(repoFields)"
        case .checkout(let path):
            "cd \(ClaudeCommand.shellQuote(path)) && gh repo view --json \(repoFields)"
        }
    }

    /// `gh pr merge '<url>' --squash --match-head-commit <sha> [--delete-branch] [--auto]`. Throws if the head isn't a
    /// commit SHA (there must always be one to match).
    public static func mergeCommand(_ request: MergeRequest) throws(MergeFailure) -> String {
        guard isCommitSHA(request.headRefOid) else {
            throw MergeFailure(reason: .other, message: "Foreman doesn't know the PR's head commit, so it won't merge.")
        }
        var parts = ["cd / && gh pr merge", ClaudeCommand.shellQuote(request.url)]
        if let method = request.method { parts.append(method.flag) }
        parts += ["--match-head-commit", request.headRefOid]
        if request.deleteBranch { parts.append("--delete-branch") }
        if request.auto { parts.append("--auto") }
        return parts.joined(separator: " ")
    }

    public static func disableAutoCommand(prUrl: String) -> String {
        "cd / && gh pr merge \(ClaudeCommand.shellQuote(prUrl)) --disable-auto"
    }

    static func isCommitSHA(_ value: String) -> Bool {
        (7...64).contains(value.count) && value.allSatisfy(\.isHexDigit)
    }

    /// `https://github.com/o/r/pull/1` → `https://github.com/o/r`.
    public static func repoURL(ofPullRequest url: String) -> String? {
        guard let parsed = URL(string: url), let host = parsed.host(), let scheme = parsed.scheme else { return nil }
        let parts = parsed.pathComponents.filter { $0 != "/" }
        guard parts.count >= 4, parts[2] == "pull" else { return nil }
        return "\(scheme)://\(host)/\(parts[0])/\(parts[1])"
    }

    private static func describe(_ repo: RepoReference) -> String {
        switch repo {
        case .pullRequest(let url): repoURL(ofPullRequest: url) ?? url
        case .checkout(let path): path
        }
    }

    // MARK: Parsing

    /// The JSON object `gh` printed: the whole output, or (a login shell may print other lines first) its last line
    /// that starts with `{`.
    static func jsonObject<T: Decodable>(_ type: T.Type, from stdout: String) -> T? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let whole = try? decoder.decode(T.self, from: Data(stdout.utf8)) { return whole }
        for line in stdout.split(whereSeparator: \.isNewline).reversed()
        where line.trimmingCharacters(in: .whitespaces).hasPrefix("{") {
            if let value = try? decoder.decode(T.self, from: Data(line.utf8)) { return value }
        }
        return nil
    }

    private struct ViewReply: Decodable {
        var title: String
        var number: Int
        var url: String?
        var state: String
        var isDraft: Bool?
        var baseRefName: String?
        var headRefOid: String
        var mergeable: String?
        var mergeStateStatus: String?
        var reviewDecision: String?
        var statusCheckRollup: [RollupCheck]?
        var autoMergeRequest: AutoMerge?

        struct AutoMerge: Decodable {
            var mergeMethod: String?
            var enabledAt: Date?
            var enabledBy: Login?
        }

        struct Login: Decodable { var login: String? }
    }

    /// Reads `gh pr view --json title,number,…` (see `viewFields`).
    public static func parseStatus(_ stdout: String, url: String) throws(PRCheckError) -> PRMergeStatus {
        guard let reply = jsonObject(ViewReply.self, from: stdout),
            let state = PRState(rawValue: reply.state.lowercased())
        else { throw .unexpectedOutput(url: url, output: stdout) }
        return PRMergeStatus(
            url: reply.url ?? url,
            number: reply.number,
            title: reply.title,
            state: state,
            isDraft: reply.isDraft ?? false,
            baseRefName: reply.baseRefName ?? "main",
            headRefOid: reply.headRefOid,
            mergeable: reply.mergeable.flatMap(PRMergeable.init(rawValue:)) ?? .unknown,
            mergeStateStatus: reply.mergeStateStatus.flatMap(PRMergeStateStatus.init(rawValue:)) ?? .unknown,
            reviewDecision: reply.reviewDecision.flatMap(PRReviewDecision.init(rawValue:)),
            checks: checks(reply.statusCheckRollup ?? []),
            autoMerge: reply.autoMergeRequest.map {
                PRAutoMerge(
                    method: $0.mergeMethod.flatMap { MergeMethod(rawValue: $0.lowercased()) },
                    enabledAt: $0.enabledAt, enabledBy: $0.enabledBy?.login)
            })
    }

    /// One entry of `statusCheckRollup`: a `CheckRun` (status + conclusion) or a `StatusContext` (state).
    struct RollupCheck: Decodable {
        var __typename: String?
        var name: String?
        /// CheckRun: its workflow's name (empty for checks that aren't GitHub Actions).
        var workflowName: String?
        var context: String?
        var status: String?
        var conclusion: String?
        var state: String?

        /// `Workflow / job` as GitHub shows it, else the bare name, else the status context.
        var qualifiedName: String {
            let job = name ?? context ?? "check"
            guard name != nil, let workflowName, !workflowName.isEmpty else { return job }
            return "\(workflowName) / \(job)"
        }
    }

    static func checks(_ rollup: [RollupCheck]) -> PRChecks {
        var checks = PRChecks()
        for check in rollup {
            let name = check.name ?? check.context ?? "check"
            switch outcome(check) {
            case .passed: checks.passed += 1
            case .pending: checks.pending += 1
            case .failed:
                checks.failed += 1
                checks.failing.append(name)
            }
        }
        return checks
    }

    enum CheckOutcome { case passed, pending, failed }

    static func outcome(_ check: RollupCheck) -> CheckOutcome {
        if check.__typename == "StatusContext" || (check.status == nil && check.state != nil) {
            switch (check.state ?? "").uppercased() {
            case "SUCCESS": return .passed
            case "FAILURE", "ERROR": return .failed
            default: return .pending  // PENDING, EXPECTED
            }
        }
        guard (check.status ?? "").uppercased() == "COMPLETED" else { return .pending }
        switch (check.conclusion ?? "").uppercased() {
        case "SUCCESS", "NEUTRAL", "SKIPPED": return .passed
        case "": return .pending
        default: return .failed  // FAILURE, CANCELLED, TIMED_OUT, ACTION_REQUIRED, STARTUP_FAILURE, STALE
        }
    }

    /// Reads the GraphQL reply of `mergeQueueCommand`.
    static func parseMergeQueue(_ stdout: String) -> (enabled: Bool, inQueue: Bool)? {
        struct Reply: Decodable {
            struct DataField: Decodable { var resource: Resource? }
            struct Resource: Decodable {
                var isMergeQueueEnabled: Bool?
                var isInMergeQueue: Bool?
            }
            var data: DataField?
        }
        guard let resource = jsonObject(Reply.self, from: stdout)?.data?.resource else { return nil }
        return (resource.isMergeQueueEnabled ?? false, resource.isInMergeQueue ?? false)
    }

    /// Reads `gh repo view --json squashMergeAllowed,mergeCommitAllowed,rebaseMergeAllowed,deleteBranchOnMerge`.
    public static func parseRepoSettings(_ stdout: String, url: String) throws(PRCheckError) -> RepoMergeSettings {
        struct Reply: Decodable {
            var squashMergeAllowed: Bool?
            var mergeCommitAllowed: Bool?
            var rebaseMergeAllowed: Bool?
            var deleteBranchOnMerge: Bool?
        }
        guard let reply = jsonObject(Reply.self, from: stdout) else { throw .unexpectedOutput(url: url, output: stdout) }
        var methods: [MergeMethod] = []
        if reply.squashMergeAllowed == true { methods.append(.squash) }
        if reply.mergeCommitAllowed == true { methods.append(.merge) }
        if reply.rebaseMergeAllowed == true { methods.append(.rebase) }
        return RepoMergeSettings(allowedMethods: methods, deleteBranchOnMerge: reply.deleteBranchOnMerge ?? false)
    }
}

// MARK: - The coordinator's merge flow

/// Why the coordinator can't merge a feature's PR.
public enum MergeError: Error, Sendable, Equatable, LocalizedError {
    /// No `PRMerger` was configured.
    case unavailable
    case notInReview(featureId: Int64)
    case noPullRequest(featureId: Int64)
    /// The feature left review, or got another PR, after the confirmation was prepared.
    case changed(featureId: Int64)
    /// A merge of it is already running.
    case inFlight(featureId: Int64)

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Merging isn't available."
        case .notInReview(let id): "Feature #\(id) isn't in Review: only features in Review can be merged."
        case .noPullRequest(let id): "Feature #\(id) has no pull request recorded."
        case .changed(let id):
            "Feature #\(id) changed since the merge was confirmed (it left Review, or its PR changed). Nothing was merged."
        case .inFlight(let id): "Feature #\(id) is already being merged."
        }
    }
}

/// What the user picks in the merge confirmation.
public struct MergeOptions: Sendable, Hashable {
    public var method: MergeMethod
    /// `--delete-branch`: the remote branch only (see `GitHubCLIMerger`). Ignored with auto-merge and merge queues.
    public var deleteBranch: Bool
    /// `--auto`: merge once the requirements pass.
    public var auto: Bool

    public init(method: MergeMethod, deleteBranch: Bool = false, auto: Bool = false) {
        self.method = method
        self.deleteBranch = deleteBranch
        self.auto = auto
    }
}

/// Everything the merge confirmation shows (`ExecutionCoordinator.prepareMerge`). The merge matches the head commit
/// read here.
public struct MergePreparation: Sendable, Hashable, Identifiable {
    public var featureId: Int64
    public var featureTitle: String
    /// The feature's `prUrl`, trimmed: what `gh` is given.
    public var prUrl: String
    public var status: PRMergeStatus
    public var repo: RepoMergeSettings
    /// The project's method if the repo allows it, else the repo's first.
    public var defaultMethod: MergeMethod
    public var deleteBranchByDefault: Bool
    /// The run id of the feature's session, while one is starting or open and not idle at its prompt.
    public var liveSessionRunId: Int64?

    public var id: Int64 { featureId }

    public init(
        featureId: Int64, featureTitle: String, prUrl: String, status: PRMergeStatus,
        repo: RepoMergeSettings = .unknown, defaultMethod: MergeMethod = .squash, deleteBranchByDefault: Bool = false,
        liveSessionRunId: Int64? = nil
    ) {
        self.featureId = featureId
        self.featureTitle = featureTitle
        self.prUrl = prUrl
        self.status = status
        self.repo = repo
        self.defaultMethod = defaultMethod
        self.deleteBranchByDefault = deleteBranchByDefault
        self.liveSessionRunId = liveSessionRunId
    }

    /// The options the confirmation starts with: auto-merge on while checks are pending.
    public var defaultOptions: MergeOptions {
        MergeOptions(method: defaultMethod, deleteBranch: deleteBranchByDefault, auto: status.checks.state == .pending)
    }

    /// Why the PR can't be merged from here at all, or nil.
    public var refusal: String? {
        switch status.state {
        case .merged: return "This pull request is already merged."
        case .closed: return "This pull request is closed."
        case .open: break
        }
        if status.isDraft { return "This pull request is a draft. Mark it ready for review on GitHub first." }
        if status.isInMergeQueue { return "This pull request is already in the merge queue." }
        return nil
    }

    /// Auto-merge is on: the confirmation offers to cancel it rather than merge.
    public var hasAutoMerge: Bool { status.state == .open && status.autoMerge != nil }

    /// The `gh pr merge` the options make: always matching the head shown here; no method for a merge queue (it sets
    /// one); no branch deletion with auto-merge or a queue (nothing merges now).
    public func request(_ options: MergeOptions) -> MergeRequest {
        let queue = status.isMergeQueueEnabled
        return MergeRequest(
            url: prUrl, method: queue ? nil : options.method, headRefOid: status.headRefOid,
            deleteBranch: options.deleteBranch && !options.auto && !queue, auto: options.auto)
    }

    /// "Session #12 is still running and may push more commits."
    public var liveSessionWarning: String? {
        liveSessionRunId.map { "Session #\($0) is still running and may push more commits." }
    }

    /// The Send Back note to suggest before merging, when the PR can't merge as it is.
    public var suggestedSendBackNote: String? {
        if status.isConflicting || status.isBehind { return "Rebase onto \(status.baseRefName) and resolve conflicts" }
        if status.checks.state == .failing { return "Fix the failing checks" }
        if status.reviewDecision == .changesRequested { return "Address the review comments" }
        return nil
    }
}

/// What a merge from the app did.
public enum MergeOutcome: Sendable, Hashable {
    case merged(MergeMethod?)
    /// GitHub merges it once the requirements pass.
    case autoMergeEnabled(MergeMethod?)
    /// The base uses a merge queue: the PR was added to it (or will be, once its checks pass).
    case queued

    /// The note written on the feature (author `user`).
    public var note: String {
        switch self {
        case .merged(let method): method.map { "Merged via Foreman (\($0.rawValue))" } ?? "Merged via Foreman"
        case .autoMergeEnabled(let method):
            method.map { "Auto-merge enabled via Foreman (\($0.rawValue))" } ?? "Auto-merge enabled via Foreman"
        case .queued: "Added to the merge queue via Foreman"
        }
    }
}

/// A PR waiting on GitHub after a merge from the app.
public enum PendingMerge: Sendable, Hashable {
    case autoMerge(MergeMethod?)
    case queued
    /// gh merged it, and GitHub hasn't reported it merged yet.
    case merging

    /// A short badge.
    public var title: String {
        switch self {
        case .autoMerge: "Auto-merge"
        case .queued: "Queued"
        case .merging: "Merging"
        }
    }
}
