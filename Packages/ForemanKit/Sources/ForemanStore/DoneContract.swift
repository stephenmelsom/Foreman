import Foundation

/// A feature's definition of done: the project's `doneKind` + `doneChecklist`, plus the feature's own `acceptance`.
///
/// The MCP server enforces it: a feature can't enter `review` or `done` until the evidence the kind demands is recorded
/// (a PR URL for `.pr`, a branch for `.commit`). The app only warns, and can override.
public struct DoneContract: Codable, Sendable, Hashable {
    public var kind: DoneKind
    public var checklist: String
    public var acceptance: String

    public init(kind: DoneKind, checklist: String, acceptance: String = "") {
        self.kind = kind
        self.checklist = checklist
        self.acceptance = acceptance
    }

    public init(project: Project, feature: Feature) {
        self.init(kind: project.doneKind, checklist: project.doneChecklist, acceptance: feature.acceptance)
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

    public var errorDescription: String? {
        switch self {
        case .missingPullRequest(let status):
            "This project's definition of done is an open pull request: record pr_url (an http(s) URL) and branch before setting the status to \(status.rawValue)."
        case .pullRequestNotMerged:
            "This project's features are done when their pull request merges. Set the status to review; Foreman moves it to done once the PR is merged."
        case .missingBranch(let status):
            "This project's definition of done is a commit on a branch: record branch before setting the status to \(status.rawValue)."
        }
    }
}
