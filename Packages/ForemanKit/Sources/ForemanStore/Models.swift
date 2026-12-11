import Foundation
import GRDB

/// Where a feature is in its lifecycle: `ready` → Execute → `inProgress` → PR opened → `review` → PR merged → `done`.
public enum FeatureStatus: String, Codable, Sendable, CaseIterable, Hashable {
    case idea
    case ready
    case inProgress = "in_progress"
    case review
    case done
    case dropped

    /// Display and grouping order (work in flight first).
    public static let displayOrder: [FeatureStatus] = [.inProgress, .review, .ready, .idea, .done, .dropped]

    public var sortRank: Int { Self.displayOrder.firstIndex(of: self)! }

    public var title: String {
        switch self {
        case .idea: "Idea"
        case .ready: "Ready"
        case .inProgress: "In Progress"
        case .review: "Review"
        case .done: "Done"
        case .dropped: "Dropped"
        }
    }

    /// Statuses whose work is finished; Execute skips them.
    public var isClosed: Bool { self == .done || self == .dropped }
}

/// What "done" means for a project's features: what must exist before a feature may enter `review`.
public enum DoneKind: String, Codable, Sendable, CaseIterable, Hashable {
    /// A pull request is open and its URL is recorded (`prUrl`).
    case pr
    /// The work is committed on a recorded `branch`.
    case commit
    /// No check; the human decides.
    case manual

    public var title: String {
        switch self {
        case .pr: "Pull request opened"
        case .commit: "Committed on a branch"
        case .manual: "Manual"
        }
    }
}

public enum PRState: String, Codable, Sendable, CaseIterable, Hashable {
    case open, merged, closed
}

/// How a pull request is merged (`gh pr merge --squash|--merge|--rebase`).
public enum MergeMethod: String, Codable, Sendable, CaseIterable, Hashable {
    case squash, merge, rebase

    /// Preference order when the project sets none: the first one the repo allows.
    public static let preferenceOrder: [MergeMethod] = [.squash, .merge, .rebase]

    public var title: String {
        switch self {
        case .squash: "Squash and merge"
        case .merge: "Create a merge commit"
        case .rebase: "Rebase and merge"
        }
    }

    /// The `gh pr merge` flag.
    public var flag: String { "--\(rawValue)" }
}

/// The rollup of a pull request's CI checks (check runs and commit statuses), as a PR refresh saw it.
public enum PRCheckState: String, Codable, Sendable, CaseIterable, Hashable {
    /// Some are still queued or running, and none has failed.
    case pending
    /// All finished, none failed (skipped and neutral count as passing).
    case passing
    /// At least one failed, errored, was cancelled or timed out.
    case failing
}

/// The PR's review decision (`gh pr view --json reviewDecision`). Nil when the repo requires no reviews.
public enum PRReviewDecision: String, Sendable, Hashable, Codable {
    case approved = "APPROVED"
    case changesRequested = "CHANGES_REQUESTED"
    case reviewRequired = "REVIEW_REQUIRED"

    public var title: String {
        switch self {
        case .approved: "Approved"
        case .changesRequested: "Changes requested"
        case .reviewRequired: "Review required"
        }
    }
}

/// What a PR refresh learns besides open/merged/closed: its checks rollup and review decision. Nil fields: no checks,
/// or no decision.
public struct PRSignals: Sendable, Hashable {
    public var checks: PRCheckState?
    public var reviewDecision: PRReviewDecision?
    /// Whether the PR conflicts with its base branch. Nil: not known (GitHub hasn't worked it out, or not checked).
    public var conflicting: Bool?

    public init(checks: PRCheckState? = nil, reviewDecision: PRReviewDecision? = nil, conflicting: Bool? = nil) {
        self.checks = checks
        self.reviewDecision = reviewDecision
        self.conflicting = conflicting
    }
}

public enum NoteKind: String, Codable, Sendable, CaseIterable, Hashable {
    /// Free-form note.
    case note
    /// A progress report from a working session.
    case progress
    /// A question for the human.
    case question
    /// Written automatically on every status change.
    case status
}

public struct Project: Codable, Sendable, Hashable, Identifiable {
    public var id: Int64?
    public var name: String
    /// Absolute path of the repository's main checkout. Unique.
    public var repoPath: String
    /// Execute passes `--worktree feat-<id>-<slug>` to claude.
    public var useWorktree: Bool
    /// Extra arguments for every `claude` launch, as typed in a shell (e.g. `--add-dir ../shared`).
    public var extraClaudeArgs: String
    /// The project's default `--model` (an alias like `opus` or a full model id). Nil: the global default.
    public var model: String?
    /// The project's default `--effort`. Nil: the global default.
    public var effort: ClaudeEffort?
    /// The project's default subagent policy. Nil: the global default.
    public var subagents: SubagentPolicy?
    /// Custom agent definitions passed with `claude --agents` (a JSON object; see `CustomAgents`). Blank: none.
    public var customAgents: String
    /// `claude --agent`: the agent the whole session runs as. Nil: none.
    public var mainAgent: String?
    public var doneKind: DoneKind
    /// Markdown checklist quoted to every session as the definition of done.
    public var doneChecklist: String
    /// Most live sessions bulk Execute runs at once for this project.
    public var maxParallel: Int
    /// When a feature reaches `done` because its PR merged, remove its worktree (if clean and no session is open).
    public var cleanUpOnMerge: Bool
    /// Cleaning up a feature's worktree also deletes its local branch, when that branch is merged.
    public var deleteMergedBranch: Bool
    /// Merge from Foreman: the method the confirmation starts with. Nil: the first the repo allows.
    public var mergeMethod: MergeMethod?
    /// Merge from Foreman: whether "delete the branch" starts on (`gh pr merge --delete-branch`).
    public var mergeDeletesBranch: Bool
    /// When a feature in review sees its PR's checks turn failing or changes requested, send it back to In Progress
    /// with that as the reason (instead of only noting it).
    public var sendBackOnFailure: Bool
    /// When a feature in review sees its PR newly conflict with its base branch, send it back to In Progress and have
    /// its session rebase and resolve the conflicts.
    public var resolveConflicts: Bool
    /// Skills and slash commands sessions are told to run, in order within each stage.
    public var workflowSteps: [WorkflowStep]
    /// Refuse `review` until every *before review* step is logged.
    public var enforceSteps: Bool
    /// Start sessions with `claude --disable-slash-commands`: no skills or commands, and so no workflow steps.
    public var disableSlashCommands: Bool
    public var createdAt: Date

    public static let defaultDoneChecklist = """
        - The repo's tests (and local CI, if it has one) pass.
        - The work is committed on its own branch and pushed.
        - A pull request is open against the default branch (`gh pr create`).
        - `update_feature` records `branch` and `pr_url`, and sets the status to `review`.
        """

    public init(
        id: Int64? = nil,
        name: String,
        repoPath: String,
        useWorktree: Bool = true,
        extraClaudeArgs: String = "",
        model: String? = nil,
        effort: ClaudeEffort? = nil,
        subagents: SubagentPolicy? = nil,
        customAgents: String = "",
        mainAgent: String? = nil,
        doneKind: DoneKind = .pr,
        doneChecklist: String = Project.defaultDoneChecklist,
        maxParallel: Int = 4,
        cleanUpOnMerge: Bool = false,
        deleteMergedBranch: Bool = false,
        mergeMethod: MergeMethod? = nil,
        mergeDeletesBranch: Bool = false,
        sendBackOnFailure: Bool = false,
        resolveConflicts: Bool = true,
        workflowSteps: [WorkflowStep] = [],
        enforceSteps: Bool = false,
        disableSlashCommands: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.repoPath = repoPath
        self.useWorktree = useWorktree
        self.extraClaudeArgs = extraClaudeArgs
        self.model = model
        self.effort = effort
        self.subagents = subagents
        self.customAgents = customAgents
        self.mainAgent = mainAgent
        self.doneKind = doneKind
        self.doneChecklist = doneChecklist
        self.maxParallel = maxParallel
        self.cleanUpOnMerge = cleanUpOnMerge
        self.deleteMergedBranch = deleteMergedBranch
        self.mergeMethod = mergeMethod
        self.mergeDeletesBranch = mergeDeletesBranch
        self.sendBackOnFailure = sendBackOnFailure
        self.resolveConflicts = resolveConflicts
        self.workflowSteps = workflowSteps
        self.enforceSteps = enforceSteps
        self.disableSlashCommands = disableSlashCommands
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, model, effort, subagents
        case customAgents = "custom_agents"
        case mainAgent = "main_agent"
        case repoPath = "repo_path"
        case useWorktree = "use_worktree"
        case extraClaudeArgs = "extra_claude_args"
        case doneKind = "done_kind"
        case doneChecklist = "done_checklist"
        case maxParallel = "max_parallel"
        case cleanUpOnMerge = "clean_up_on_merge"
        case deleteMergedBranch = "delete_merged_branch"
        case mergeMethod = "merge_method"
        case mergeDeletesBranch = "merge_deletes_branch"
        case sendBackOnFailure = "send_back_on_failure"
        case resolveConflicts = "resolve_conflicts"
        case workflowSteps = "workflow_steps"
        case enforceSteps = "enforce_steps"
        case disableSlashCommands = "disable_slash_commands"
        case createdAt = "created_at"
    }
}

public struct Feature: Codable, Sendable, Hashable, Identifiable {
    public var id: Int64?
    public var projectId: Int64
    public var title: String
    /// Markdown spec.
    public var body: String
    /// Markdown acceptance criteria for this feature, on top of the project's done checklist.
    public var acceptance: String
    public var status: FeatureStatus
    /// Higher is more important. 0 is normal.
    public var priority: Int
    public var branch: String?
    public var prUrl: String?
    public var prState: PRState?
    /// The PR's CI checks rollup, as of the last PR refresh. Nil: not checked yet, or the PR has no checks.
    public var prChecks: PRCheckState?
    /// The PR's review decision, as of the last PR refresh. Nil: none (or not checked yet).
    public var prReviewDecision: PRReviewDecision?
    /// Whether the PR conflicts with its base branch, as of the last PR refresh that could tell. Nil: not known.
    public var prConflicting: Bool?
    /// The `--model` for this feature's sessions, overriding the project's (and a bulk Execute's). Nil: no override.
    public var model: String?
    /// The `--effort` for this feature's sessions, overriding the project's (and a bulk Execute's). Nil: no override.
    public var effort: ClaudeEffort?
    /// The subagent policy for this feature's sessions, overriding the project's (and a bulk Execute's). Nil: none.
    public var subagents: SubagentPolicy?
    /// Workflow steps this feature adds to, or skips from, the project's. Nil: none.
    public var stepOverrides: StepOverrides?
    /// `user` or `claude` (or `claude:<session>`).
    public var createdBy: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: Int64? = nil,
        projectId: Int64,
        title: String,
        body: String = "",
        acceptance: String = "",
        status: FeatureStatus = .idea,
        priority: Int = 0,
        branch: String? = nil,
        prUrl: String? = nil,
        prState: PRState? = nil,
        prChecks: PRCheckState? = nil,
        prReviewDecision: PRReviewDecision? = nil,
        prConflicting: Bool? = nil,
        model: String? = nil,
        effort: ClaudeEffort? = nil,
        subagents: SubagentPolicy? = nil,
        stepOverrides: StepOverrides? = nil,
        createdBy: String = "user",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.projectId = projectId
        self.title = title
        self.body = body
        self.acceptance = acceptance
        self.status = status
        self.priority = priority
        self.branch = branch
        self.prUrl = prUrl
        self.prState = prState
        self.prChecks = prChecks
        self.prReviewDecision = prReviewDecision
        self.prConflicting = prConflicting
        self.model = model
        self.effort = effort
        self.subagents = subagents
        self.stepOverrides = stepOverrides
        self.createdBy = createdBy
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// A short, branch-safe slug of the title: lowercase ASCII letters and digits joined by `-`, at most 40 characters.
    public var slug: String {
        var out = ""
        var lastDash = true
        for scalar in title.lowercased().unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                lastDash = false
            } else if !lastDash {
                out.append("-")
                lastDash = true
            }
            if out.count >= 40 { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "feature" : out
    }

    /// The PR's checks rollup, review decision and conflict state.
    public var prSignals: PRSignals {
        PRSignals(checks: prChecks, reviewDecision: prReviewDecision, conflicting: prConflicting)
    }

    /// The worktree / branch name Execute uses: `feat-<id>-<slug>`.
    public var worktreeName: String { "feat-\(id ?? 0)-\(slug)" }

    enum CodingKeys: String, CodingKey {
        case id
        case projectId = "project_id"
        case title, body, acceptance, status, priority, branch, model, effort, subagents
        case stepOverrides = "step_overrides"
        case prUrl = "pr_url"
        case prState = "pr_state"
        case prChecks = "pr_checks"
        case prReviewDecision = "pr_review_decision"
        case prConflicting = "pr_conflicting"
        case createdBy = "created_by"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

public struct Note: Codable, Sendable, Hashable, Identifiable {
    public var id: Int64?
    public var featureId: Int64
    /// `user`, `foreman` (the app's own automation) or `claude:<session>`.
    public var author: String
    public var kind: NoteKind
    public var body: String
    public var createdAt: Date
    /// The question note this one answers. Nil for every note that isn't a reply.
    public var replyTo: Int64?

    public init(
        id: Int64? = nil, featureId: Int64, author: String, kind: NoteKind = .note, body: String,
        createdAt: Date = Date(), replyTo: Int64? = nil
    ) {
        self.id = id
        self.featureId = featureId
        self.author = author
        self.kind = kind
        self.body = body
        self.createdAt = createdAt
        self.replyTo = replyTo
    }

    public var isFromClaude: Bool { author.hasPrefix("claude") }

    enum CodingKeys: String, CodingKey {
        case id
        case featureId = "feature_id"
        case author, kind, body
        case createdAt = "created_at"
        case replyTo = "reply_to"
    }
}

/// One Claude Code session started by Execute (or Resume).
public struct Run: Codable, Sendable, Hashable, Identifiable {
    public var id: Int64?
    public var featureId: Int64
    /// The claude `--session-id` UUID (lowercase).
    public var sessionId: String
    /// `--worktree` name, when the project uses worktrees.
    public var worktreeName: String?
    /// Directory the terminal started in.
    public var workingDirectory: String
    /// The launcher's terminal id, once the session exists: Ghostty's stable terminal id (a UUID), or the tmux
    /// session name (`foreman-<feature id>`). The column keeps its original name.
    public var ghosttyTerminalId: String?
    /// The `--model` the session was started with. Nil: none was passed (claude's own default).
    public var model: String?
    /// The `--effort` the session was started with. Nil: none was passed.
    public var effort: ClaudeEffort?
    /// The subagent policy the session was started with (Resume reapplies it). Nil: none (no flags).
    public var subagents: SubagentPolicy?
    public var startedAt: Date
    /// When the app first saw the run's terminal gone (`FeatureStore.endRun`). Nil while it is open, and for runs
    /// whose terminal never opened or that were superseded before their end was seen.
    public var endedAt: Date?
    /// Tokens, cost and duration from the session's transcript. Nil: not read (yet), or there is no transcript.
    public var usage: RunUsage?

    /// Wall-clock seconds: from the transcript, else from start to end. Nil: neither is known.
    public var duration: TimeInterval? {
        if let usage, usage.responses > 0 { return usage.duration }
        return endedAt.map { max(0, $0.timeIntervalSince(startedAt)) }
    }

    public init(
        id: Int64? = nil,
        featureId: Int64,
        sessionId: String,
        worktreeName: String? = nil,
        workingDirectory: String,
        ghosttyTerminalId: String? = nil,
        model: String? = nil,
        effort: ClaudeEffort? = nil,
        subagents: SubagentPolicy? = nil,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        usage: RunUsage? = nil
    ) {
        self.id = id
        self.featureId = featureId
        self.sessionId = sessionId
        self.worktreeName = worktreeName
        self.workingDirectory = workingDirectory
        self.ghosttyTerminalId = ghosttyTerminalId
        self.model = model
        self.effort = effort
        self.subagents = subagents
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.usage = usage
    }

    enum CodingKeys: String, CodingKey {
        case id
        case featureId = "feature_id"
        case sessionId = "session_id"
        case worktreeName = "worktree_name"
        case workingDirectory = "working_directory"
        case model, effort, subagents, usage
        case ghosttyTerminalId = "ghostty_terminal_id"
        case startedAt = "started_at"
        case endedAt = "ended_at"
    }
}

/// One "blocked by" edge: `featureId` can't start until `blockedBy` is done.
public struct FeatureDependency: Codable, Sendable, Hashable {
    public var featureId: Int64
    public var blockedBy: Int64
    public var createdAt: Date

    public init(featureId: Int64, blockedBy: Int64, createdAt: Date = Date()) {
        self.featureId = featureId
        self.blockedBy = blockedBy
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case featureId = "feature_id"
        case blockedBy = "blocked_by"
        case createdAt = "created_at"
    }
}

/// A short reference to another feature: enough to list it as a blocker or dependent.
public struct FeatureRef: Codable, Sendable, Hashable, Identifiable {
    public var id: Int64
    public var title: String
    public var status: FeatureStatus
    public var projectId: Int64

    public init(id: Int64, title: String, status: FeatureStatus, projectId: Int64) {
        self.id = id
        self.title = title
        self.status = status
        self.projectId = projectId
    }

    public init(_ feature: Feature) {
        self.init(id: feature.id ?? 0, title: feature.title, status: feature.status, projectId: feature.projectId)
    }

    enum CodingKeys: String, CodingKey {
        case id, title, status
        case projectId = "project_id"
    }
}

/// Everything about one feature: what `get_feature` returns and the detail view shows.
public struct FeatureDetail: Codable, Sendable, Hashable {
    public var feature: Feature
    public var project: Project
    public var notes: [Note]
    public var runs: [Run]
    public var contract: DoneContract
    /// The workflow steps that apply, with whether each is logged.
    public var workflow: [WorkflowStepStatus]
    /// The features this one waits on, by id.
    public var blockedBy: [FeatureRef]
    /// The features waiting on this one, by id.
    public var blocks: [FeatureRef]

    public init(
        feature: Feature, project: Project, notes: [Note], runs: [Run], blockedBy: [FeatureRef] = [],
        blocks: [FeatureRef] = []
    ) {
        self.feature = feature
        self.project = project
        self.notes = notes
        self.runs = runs
        self.blockedBy = blockedBy
        self.blocks = blocks
        self.contract = DoneContract(project: project, feature: feature)
        self.workflow = Workflow.status(of: contract.steps, notes: notes)
    }
}

// MARK: - GRDB

extension Project: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "projects"
    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

extension Feature: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "features"
    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

extension Note: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "notes"
    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

extension Run: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "runs"
    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

extension FeatureDependency: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "feature_dependencies"
}
