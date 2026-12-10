import Foundation

/// When in a feature's life a workflow step is to be run.
public enum WorkflowStage: String, Codable, Sendable, CaseIterable, Hashable {
    case beforeStart = "before_start"
    case beforeReview = "before_review"
    case afterFeedback = "after_feedback"

    public var title: String {
        switch self {
        case .beforeStart: "Before starting"
        case .beforeReview: "Before review"
        case .afterFeedback: "After review feedback"
        }
    }
}

/// A skill or slash command a feature's sessions are told to run, and when.
public struct WorkflowStep: Codable, Sendable, Hashable, Identifiable {
    /// With its leading slash, e.g. `/code-review`.
    public var command: String
    /// Arguments, e.g. `high`. May be empty.
    public var args: String
    public var stage: WorkflowStage

    public init(command: String, args: String = "", stage: WorkflowStage = .beforeReview) {
        self.command = command
        self.args = args
        self.stage = stage
    }

    /// The command and its arguments, as a session logs it: `/code-review high`.
    public var label: String { args.isEmpty ? command : "\(command) \(args)" }

    /// Unique within a list of steps.
    public var id: String { "\(stage.rawValue) \(label)" }

    /// The step on one line with a single leading slash, or nil without a command. Words typed into `command` after
    /// the name move to the front of `args`.
    public var normalised: WorkflowStep? {
        let words = Self.words(command)
        guard let first = words.first else { return nil }
        let name = String(first.drop(while: { $0 == "/" }))
        guard !name.isEmpty else { return nil }
        let args = (words.dropFirst() + Self.words(args)).joined(separator: " ")
        return WorkflowStep(command: "/" + name, args: args, stage: stage)
    }

    /// `text` split at whitespace and control characters (a step is typed into command lines and quoted in notes).
    private static func words(_ text: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        return text.unicodeScalars.split(whereSeparator: { separators.contains($0) }).map { String($0) }
    }

    /// `steps` normalised, without blanks or duplicates.
    public static func normalise(_ steps: [WorkflowStep]) -> [WorkflowStep] {
        var seen = Set<String>()
        return steps.compactMap(\.normalised).filter { seen.insert($0.id).inserted }
    }
}

/// A feature's changes to its project's steps.
public struct StepOverrides: Codable, Sendable, Hashable {
    /// Steps only this feature has, after the project's.
    public var added: [WorkflowStep]
    /// `WorkflowStep.id`s of project steps this feature doesn't run.
    public var skipped: [String]

    public init(added: [WorkflowStep] = [], skipped: [String] = []) {
        self.added = added
        self.skipped = skipped
    }

    public var isEmpty: Bool { added.isEmpty && skipped.isEmpty }

    /// Gives the feature `step`: un-skips it if the project has it, else adds it (once). A blank command does nothing.
    public mutating func add(_ step: WorkflowStep, projectSteps: [WorkflowStep]) {
        guard let step = step.normalised else { return }
        if projectSteps.contains(where: { $0.id == step.id }) {
            skipped.removeAll { $0 == step.id }
        } else if !added.contains(where: { $0.id == step.id }) {
            added.append(step)
        }
    }

    /// Takes `step` away from the feature: drops it if the feature added it, and skips it if the project has it.
    public mutating func remove(_ step: WorkflowStep, projectSteps: [WorkflowStep]) {
        added.removeAll { $0.id == step.id }
        if projectSteps.contains(where: { $0.id == step.id }), !skipped.contains(step.id) {
            skipped.append(step.id)
        }
    }
}

/// A step and whether the notes say it has been run.
public struct WorkflowStepStatus: Codable, Sendable, Hashable {
    public var step: WorkflowStep
    public var done: Bool
}

public enum Workflow {
    /// What a session starts a `progress` note with to log a step: `Step done: /code-review high`.
    public static let donePrefix = "Step done:"

    /// The steps that apply to `feature`, in stage order: the project's without the skipped ones, then the feature's
    /// own. None when the project disables skills and commands, as a session couldn't run them.
    public static func steps(project: Project, feature: Feature) -> [WorkflowStep] {
        guard !project.disableSlashCommands else { return [] }
        let overrides = feature.stepOverrides ?? StepOverrides()
        let skipped = Set(overrides.skipped)
        let all = WorkflowStep.normalise(
            project.workflowSteps.filter { !skipped.contains($0.id) } + overrides.added)
        return WorkflowStage.allCases.flatMap { stage in all.filter { $0.stage == stage } }
    }

    /// Each step with whether a `progress` note logs it. An *after review feedback* step only counts notes since the
    /// feature was last moved from Review back to In Progress.
    public static func status(of steps: [WorkflowStep], notes: [Note]) -> [WorkflowStepStatus] {
        let sentBack = "\(FeatureStatus.review.title) → \(FeatureStatus.inProgress.title)"
        let feedback = notes.filter { $0.kind == .status && $0.body.hasPrefix(sentBack) }.compactMap(\.id).max()
        return steps.map { step in
            let done = notes.contains { note in
                guard note.kind == .progress else { return false }
                if step.stage == .afterFeedback {
                    guard let feedback, let id = note.id, id > feedback else { return false }
                }
                return logs(note.body, step: step)
            }
            return WorkflowStepStatus(step: step, done: done)
        }
    }

    /// Whether a line of `body` is `Step done: <label>`, optionally in backticks or bold, and optionally followed by
    /// a remark set off by punctuation (`Step done: /simplify (nothing to change)`). More arguments make it a
    /// different step.
    static func logs(_ body: String, step: WorkflowStep) -> Bool {
        body.split(whereSeparator: \.isNewline).contains { line in
            var text = line.replacingOccurrences(of: "`", with: "")
                .replacingOccurrences(of: "**", with: "")
                .drop(while: { $0 == "-" || $0.isWhitespace })
            guard text.lowercased().hasPrefix(donePrefix.lowercased()) else { return false }
            text = text.dropFirst(donePrefix.count).drop(while: \.isWhitespace)
            guard text.hasPrefix(step.label) else { return false }
            let rest = text.dropFirst(step.label.count)
            guard let next = rest.first else { return true }
            if next.isWhitespace {
                let remark = rest.drop(while: \.isWhitespace)
                // A hyphen must be followed by a space: `--fix` is another argument.
                return remark.isEmpty || remark.hasPrefix("- ") || remark.first.map { "–—(:;,".contains($0) } == true
            }
            // `.` or `:` may also continue a name (`/a` vs `/a:b`), so it must end the line or precede a space.
            return ".,;:".contains(next) && rest.dropFirst().first.map(\.isWhitespace) != false
        }
    }

    /// How a session is told to run and log steps.
    public static let instructions =
        "Run each step at its stage (the Skill tool for a skill or command, the Workflow tool for a saved workflow). "
        + "After each, call add_note with kind progress and a body starting \"\(donePrefix) <step exactly as "
        + "written>\". If you can't run one, don't log it: ask with a question note."

    /// The steps as a checklist by stage, with `instructions`; nil without steps.
    public static func markdown(_ statuses: [WorkflowStepStatus], enforced: Bool) -> String? {
        guard !statuses.isEmpty else { return nil }
        var lines = ["Workflow steps:", instructions]
        if enforced, statuses.contains(where: { $0.step.stage == .beforeReview }) {
            lines.append("Foreman refuses status review until every \"Before review\" step is logged.")
        }
        for stage in WorkflowStage.allCases {
            let inStage = statuses.filter { $0.step.stage == stage }
            guard !inStage.isEmpty else { continue }
            lines += ["", "\(stage.title):"] + inStage.map { "- [\($0.done ? "x" : " ")] \($0.step.label)" }
        }
        return lines.joined(separator: "\n")
    }
}
