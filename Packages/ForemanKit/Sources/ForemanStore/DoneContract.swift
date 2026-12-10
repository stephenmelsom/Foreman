import Foundation

/// A feature's definition of done: the project's `doneKind` + `doneChecklist`, plus the feature's own `acceptance`.
///
/// The MCP server enforces it: a feature can't enter `review` or `done` until the evidence the kind demands is recorded
/// (a PR URL for `.pr`, a branch for `.commit`). The app only warns, and can override.
public struct DoneContract: Codable, Sendable, Hashable {
    public var kind: DoneKind
    public var checklist: String
    public var acceptance: String
    /// The workflow steps that apply to the feature (`Workflow.steps`).
    public var steps: [WorkflowStep]
    /// Whether the *before review* steps must be logged before `review`.
    public var enforceSteps: Bool

    public init(
        kind: DoneKind, checklist: String, acceptance: String = "", steps: [WorkflowStep] = [],
        enforceSteps: Bool = false
    ) {
        self.kind = kind
        self.checklist = checklist
        self.acceptance = acceptance
        self.steps = steps
        self.enforceSteps = enforceSteps
    }

    public init(project: Project, feature: Feature) {
        self.init(
            kind: project.doneKind, checklist: project.doneChecklist, acceptance: feature.acceptance,
            steps: Workflow.steps(project: project, feature: feature), enforceSteps: project.enforceSteps)
    }

    /// Statuses that claim the work is finished, so the contract applies to them.
    public static let gatedStatuses: Set<FeatureStatus> = [.review, .done]

    /// Checks that `feature` (as it will be after the change) may move into `status`.
    /// Statuses outside `gatedStatuses` always pass.
    public func validate(moving feature: Feature, to status: FeatureStatus) throws(DoneContractViolation) {
        guard Self.gatedStatuses.contains(status) else { return }
        switch kind {
        case .pr:
            guard feature.prUrl.flatMap(Self.webURL) != nil else { throw .missingPullRequest(status: status) }
            // Done means merged: the app's PR refresh records that. Anyone else skipping review needs an override.
            if status == .done, feature.prState != .merged { throw .pullRequestNotMerged }
        case .commit:
            if feature.branch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                throw .missingBranch(status: status)
            }
        case .manual:
            return
        }
    }

    /// Checks that the *before review* steps are logged in `notes`, when the project enforces them. Applies to a move
    /// into `review`, and to `done` straight from elsewhere in a project without pull requests. A pull request
    /// project's `done` records a merge, which must always go through.
    public func validateSteps(notes: [Note], from old: FeatureStatus, to status: FeatureStatus)
        throws(DoneContractViolation)
    {
        guard enforceSteps, status == .review || (status == .done && old != .review && kind != .pr) else { return }
        let missing = Workflow.status(of: steps.filter { $0.stage == .beforeReview }, notes: notes)
            .filter { !$0.done }.map(\.step.label)
        if !missing.isEmpty { throw .missingSteps(missing, status: status) }
    }

    /// `text` as an http(s) URL with a host, or nil.
    static func webURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
            scheme == "https" || scheme == "http", url.host?.isEmpty == false
        else { return nil }
        return url
    }

    /// The contract as markdown, for prompts and `get_feature`.
    public var markdown: String {
        var text = "Definition of done (\(kind.title)):\n\(checklist.trimmingCharacters(in: .whitespacesAndNewlines))"
        let extra = acceptance.trimmingCharacters(in: .whitespacesAndNewlines)
        if !extra.isEmpty {
            text += "\n\nAcceptance criteria for this feature:\n\(extra)"
        }
        return text
    }
}

public enum DoneContractViolation: Error, Sendable, Equatable, LocalizedError {
    case missingPullRequest(status: FeatureStatus)
    case missingBranch(status: FeatureStatus)
    case pullRequestNotMerged
    case missingSteps([String], status: FeatureStatus)

    public var errorDescription: String? {
        switch self {
        case .missingPullRequest(let status):
            "This project's definition of done is an open pull request: record pr_url (an http(s) URL) and branch before setting the status to \(status.rawValue)."
        case .pullRequestNotMerged:
            "This project's features are done when their pull request merges. Set the status to review; Foreman moves it to done once the PR is merged."
        case .missingSteps(let steps, let status):
            "Workflow steps not logged yet: \(steps.joined(separator: ", ")). Run each, log it with add_note (kind "
                + "progress, body \"\(Workflow.donePrefix) <step>\"), then set the status to \(status.rawValue) again."
        case .missingBranch(let status):
            "This project's definition of done is a commit on a branch: record branch before setting the status to \(status.rawValue)."
        }
    }
}
