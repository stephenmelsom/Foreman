import Foundation
import ForemanStore

/// A linked worktree, as `git worktree list --porcelain` describes it.
public struct GitWorktree: Sendable, Hashable {
    public var path: String
    /// The checked-out branch's short name (`refs/heads/` dropped). Nil when detached or bare.
    public var branch: String?
    public var isLocked: Bool
    /// Why it is locked, if git was told.
    public var lockReason: String?
    /// Its directory is gone; `git worktree prune` forgets it.
    public var isPrunable: Bool

    public init(path: String, branch: String? = nil, isLocked: Bool = false, lockReason: String? = nil, isPrunable: Bool = false) {
        self.path = path
        self.branch = branch
        self.isLocked = isLocked
        self.lockReason = lockReason
        self.isPrunable = isPrunable
    }

    /// Parses `git worktree list --porcelain`: blank-line separated records of `key value` lines.
    public static func parse(porcelain: String) -> [GitWorktree] {
        var out: [GitWorktree] = []
        var current: GitWorktree?
        for line in porcelain.split(separator: "\n", omittingEmptySubsequences: false) {
            let (key, value) = Self.split(line)
            if key == "worktree" {
                if let current { out.append(current) }
                current = GitWorktree(path: value ?? "")
                continue
            }
            guard current != nil else { continue }
            switch key {
            case "branch":
                let ref = value ?? ""
                current?.branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
            case "locked":
                current?.isLocked = true
                current?.lockReason = value
            case "prunable":
                current?.isPrunable = true
            default:
                break
            }
        }
        if let current { out.append(current) }
        return out
    }

    private static func split(_ line: Substring) -> (String, String?) {
        guard let space = line.firstIndex(of: " ") else { return (String(line), nil) }
        let value = line[line.index(after: space)...].trimmingCharacters(in: .whitespaces)
        return (String(line[..<space]), value.isEmpty ? nil : value)
    }
}

/// A git command that exited non-zero (or couldn't run).
public struct GitCommandError: Error, Sendable, Equatable, LocalizedError {
    public var command: String
    public var message: String

    public init(command: String, message: String) {
        self.command = command
        self.message = message
    }

    public var errorDescription: String? {
        let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? "\(command) failed." : "\(command) failed: \(detail)"
    }
}

/// The git operations worktree cleanup needs, run with the real git off the calling actor (`ProcessRunner`).
public struct WorktreeGit: Sendable {
    public var executable: URL
    public var timeout: Duration

    public init(executable: URL = URL(fileURLWithPath: "/usr/bin/git"), timeout: Duration = .seconds(30)) {
        self.executable = executable
        self.timeout = timeout
    }

    /// `git -C <directory> <arguments>`; throws `GitCommandError` (with git's stderr) when it exits non-zero.
    @discardableResult
    func run(_ arguments: [String], in directory: String) async throws -> String {
        let output = try await ProcessRunner.run(
            executable: executable, arguments: ["-C", directory] + arguments, timeout: timeout)
        guard output.status == 0 else {
            let message = output.stderr.isEmpty ? output.stdout : output.stderr
            throw GitCommandError(command: "git " + arguments.prefix(2).joined(separator: " "), message: message)
        }
        return output.stdout
    }

    /// Every worktree of the repository (its main checkout first).
    public func worktrees(repo: String) async throws -> [GitWorktree] {
        GitWorktree.parse(porcelain: try await run(["worktree", "list", "--porcelain"], in: repo))
    }

    /// `git status --porcelain` lines in the worktree: modified, staged, deleted and untracked files. Empty when clean.
    public func uncommittedChanges(worktree: String) async throws -> [String] {
        try await run(["status", "--porcelain"], in: worktree)
            .split(separator: "\n").map { String($0) }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// `git worktree remove <path>`, never forced: git itself refuses a dirty or locked worktree.
    public func removeWorktree(repo: String, path: String) async throws {
        try await run(["worktree", "remove", path], in: repo)
    }

    /// `git worktree prune`: forgets worktrees whose directory is gone.
    public func prune(repo: String) async throws {
        try await run(["worktree", "prune"], in: repo)
    }

    /// Whether `branch` is an ancestor of the main checkout's `HEAD` (merged with a merge commit or fast-forward).
    public func isMergedIntoHead(repo: String, branch: String) async -> Bool {
        (try? await run(["merge-base", "--is-ancestor", "refs/heads/\(branch)", "HEAD"], in: repo)) != nil
    }

    /// `git branch -d <branch>`: git refuses unless the branch is merged into its upstream, or into `HEAD`.
    public func deleteBranch(repo: String, branch: String) async throws {
        try await run(["branch", "-d", branch], in: repo)
    }
}

/// Why Foreman leaves a feature's worktree where it is.
public enum WorktreeBlocker: Sendable, Hashable, LocalizedError {
    /// Only done and dropped features' worktrees are cleaned up.
    case notClosed(FeatureStatus)
    /// A session for the feature is open, starting or queued.
    case liveSession
    /// Foreman couldn't ask Ghostty which terminals are open, so it can't rule out a live session.
    case livenessUnknown(String)
    /// `git worktree lock`ed.
    case locked(String?)
    /// Uncommitted or untracked files (`git status --porcelain` lines).
    case dirty([String])
    /// The directory exists but git doesn't list it as one of the repo's worktrees.
    case notAWorktree
    /// A git command failed.
    case gitFailed(String)

    /// How many changed files a `dirty` reason names before "and N more".
    public static let listedFiles = 5

    public var errorDescription: String? {
        switch self {
        case .notClosed(let status):
            "the feature is \(status.title.lowercased()); only done or dropped features' worktrees are cleaned up."
        case .liveSession:
            "its session is still open (or starting, or queued). Close the terminal first."
        case .livenessUnknown(let reason):
            "Foreman couldn't check which terminals are open, so it can't rule out a live session. \(reason)"
        case .locked(let reason):
            "it is locked (git worktree lock)" + (reason.map { ": \($0)" } ?? ".")
        case .dirty(let lines):
            "it has uncommitted changes (\(Self.describe(lines))). Commit, stash or discard them first."
        case .notAWorktree:
            "git doesn't list the folder as one of the repository's worktrees, so Foreman leaves it alone."
        case .gitFailed(let message):
            message
        }
    }

    /// `M App.swift, ?? notes.txt and 3 more`.
    static func describe(_ lines: [String]) -> String {
        let files = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        let shown = files.prefix(listedFiles).joined(separator: ", ")
        return files.count > listedFiles ? "\(shown) and \(files.count - listedFiles) more" : shown
    }
}

/// A feature's worktree and what cleaning it up would do.
public struct WorktreeCandidate: Sendable, Hashable, Identifiable {
    public var featureId: Int64
    public var featureTitle: String
    /// `feat-<id>-<slug>`: the `--worktree` name its runs used.
    public var name: String
    /// Where the worktree is (as git lists it).
    public var path: String
    /// Its checked-out branch, if any.
    public var branch: String?
    /// Its directory is gone and only git's record of it remains.
    public var isPrunable: Bool
    /// Why it would be kept. Nil: cleanup removes it.
    public var blocker: WorktreeBlocker?

    public var id: Int64 { featureId }
    public var isRemovable: Bool { blocker == nil }
}

/// What cleaning up one feature's worktree did.
public struct WorktreeCleanupReport: Sendable, Hashable, Identifiable {
    public enum BranchResult: Sendable, Hashable {
        /// Branch deletion wasn't asked for, or the worktree had no branch.
        case untouched
        case deleted(String)
        /// Kept, and why.
        case kept(String, reason: String)
    }

    public var candidate: WorktreeCandidate
    /// Nil: removed. Otherwise why it was kept.
    public var blocker: WorktreeBlocker?
    public var branch: BranchResult

    public var id: Int64 { candidate.featureId }
    public var removed: Bool { blocker == nil }

    /// One line for the feature's notes and the UI.
    public var summary: String {
        let name = candidate.name
        guard blocker == nil else {
            return "Kept worktree \(name): \(blocker?.errorDescription ?? "")"
        }
        var text = "Removed worktree \(name)."
        switch branch {
        case .untouched: break
        case .deleted(let branch): text += " Deleted its merged branch \(branch)."
        case .kept(let branch, let reason): text += " Kept branch \(branch): \(reason)"
        }
        return text
    }
}

/// A project's closed features with worktrees: the confirmation "Clean Up Closed Worktrees" shows.
public struct WorktreeCleanupPlan: Sendable, Hashable {
    public var projectId: Int64
    public var projectName: String
    /// Whether removing a worktree also deletes its merged branch (the project's setting).
    public var deletesMergedBranches: Bool
    public var candidates: [WorktreeCandidate]

    public init(projectId: Int64, projectName: String, deletesMergedBranches: Bool, candidates: [WorktreeCandidate]) {
        self.projectId = projectId
        self.projectName = projectName
        self.deletesMergedBranches = deletesMergedBranches
        self.candidates = candidates
    }

    public var toRemove: [WorktreeCandidate] { candidates.filter(\.isRemovable) }
    public var kept: [WorktreeCandidate] { candidates.filter { !$0.isRemovable } }
}

/// Finds and removes the worktrees Foreman's `--worktree` sessions made (`<repo>/.claude/worktrees/<name>`).
///
/// Never forces anything: a worktree is removed only when its feature is done or dropped, no session of it is open,
/// it isn't locked, and `git status` shows nothing uncommitted (git's own `worktree remove` refuses a dirty one too).
/// The branch is kept unless deletion is asked for *and* it is merged; even then `git branch -d` has the last word.
public struct WorktreeCleaner: Sendable {
    public var git: WorktreeGit

    public init(git: WorktreeGit = WorktreeGit()) {
        self.git = git
    }

    /// The worktree name of the feature's most recent run that had one (the one a re-Execute reuses).
    public static func worktreeName(runs: [Run]) -> String? {
        runs.last { !($0.worktreeName ?? "").isEmpty }?.worktreeName
    }

    /// `<repo>/.claude/worktrees/<name>`, where `claude --worktree <name>` puts it.
    public static func path(repo: String, name: String) -> String {
        (repo as NSString).appendingPathComponent(".claude/worktrees/\(name)")
    }

    /// The feature's worktree and what cleanup would do, or nil if it has none (never ran in one, or it is gone).
    ///
    /// - Parameter hasSession: a session of the feature is open, starting or queued (or liveness is unknown, given as
    ///   `livenessError`).
    public func inspect(
        feature: Feature, project: Project, runs: [Run], hasSession: Bool, livenessError: String? = nil
    ) async -> WorktreeCandidate? {
        guard let name = Self.worktreeName(runs: runs) else { return nil }
        let expected = Self.path(repo: project.repoPath, name: name)
        let exists = ClaudeCommand.directoryExists(expected)
        var candidate = WorktreeCandidate(
            featureId: feature.id ?? 0, featureTitle: feature.title, name: name, path: expected, branch: nil,
            isPrunable: false, blocker: nil)

        let listed: [GitWorktree]
        do {
            listed = try await git.worktrees(repo: project.repoPath)
        } catch {
            guard exists else { return nil }
            candidate.blocker = .gitFailed(error.localizedDescription)
            return candidate
        }
        let wanted = FeatureStore.normalise(expected)
        let suffix = "/.claude/worktrees/\(name)"
        guard
            let entry = listed.first(where: {
                FeatureStore.normalise($0.path) == wanted || ($0.isPrunable && $0.path.hasSuffix(suffix))
            })
        else {
            guard exists else { return nil }
            candidate.blocker = .notAWorktree
            return candidate
        }
        candidate.path = entry.path
        candidate.branch = entry.branch
        candidate.isPrunable = entry.isPrunable

        if !feature.status.isClosed {
            candidate.blocker = .notClosed(feature.status)
        } else if let livenessError {
            candidate.blocker = .livenessUnknown(livenessError)
        } else if hasSession {
            candidate.blocker = .liveSession
        } else if entry.isLocked {
            candidate.blocker = .locked(entry.lockReason)
        } else if !entry.isPrunable {
            do {
                let changes = try await git.uncommittedChanges(worktree: entry.path)
                if !changes.isEmpty { candidate.blocker = .dirty(changes) }
            } catch {
                candidate.blocker = .gitFailed(error.localizedDescription)
            }
        }
        return candidate
    }

    /// Inspects the feature's worktree afresh and removes it if nothing blocks it; then, with `deleteBranch`, deletes
    /// its branch if merged (`prMerged`, or an ancestor of the main checkout's `HEAD`). Nil if it has no worktree.
    public func cleanUp(
        feature: Feature, project: Project, runs: [Run], hasSession: Bool, livenessError: String? = nil,
        deleteBranch: Bool
    ) async -> WorktreeCleanupReport? {
        guard
            let candidate = await inspect(
                feature: feature, project: project, runs: runs, hasSession: hasSession, livenessError: livenessError)
        else { return nil }
        if let blocker = candidate.blocker {
            return WorktreeCleanupReport(candidate: candidate, blocker: blocker, branch: .untouched)
        }
        do {
            if candidate.isPrunable {
                try await git.prune(repo: project.repoPath)
            } else {
                try await git.removeWorktree(repo: project.repoPath, path: candidate.path)
            }
        } catch {
            return WorktreeCleanupReport(
                candidate: candidate, blocker: .gitFailed(error.localizedDescription), branch: .untouched)
        }
        guard deleteBranch, let branch = candidate.branch else {
            return WorktreeCleanupReport(candidate: candidate, blocker: nil, branch: .untouched)
        }
        var merged = feature.prState == .merged
        if !merged { merged = await git.isMergedIntoHead(repo: project.repoPath, branch: branch) }
        guard merged else {
            return WorktreeCleanupReport(
                candidate: candidate, blocker: nil, branch: .kept(branch, reason: "it isn't merged."))
        }
        do {
            try await git.deleteBranch(repo: project.repoPath, branch: branch)
            return WorktreeCleanupReport(candidate: candidate, blocker: nil, branch: .deleted(branch))
        } catch {
            return WorktreeCleanupReport(
                candidate: candidate, blocker: nil, branch: .kept(branch, reason: error.localizedDescription))
        }
    }
}
