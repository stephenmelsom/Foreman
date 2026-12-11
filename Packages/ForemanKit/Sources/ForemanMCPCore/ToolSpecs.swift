import ForemanStore

/// One MCP tool: its name, description and JSON Schema for the arguments.
public struct ToolSpec: Sendable, Hashable {
    public let name: String
    public let description: String
    public let schema: JSONValue

    public init(name: String, description: String, properties: [String: JSONValue], required: [String] = []) {
        self.name = name
        self.description = description
        var schema: [String: JSONValue] = [
            "type": "object",
            "properties": .object(properties),
            "additionalProperties": false,
        ]
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        self.schema = .object(schema)
    }

    /// The argument names the schema allows.
    var argumentNames: Set<String> {
        guard case .object(let s) = schema, case .object(let props)? = s["properties"] else { return [] }
        return Set(props.keys)
    }
}

private func prop(_ type: String, _ description: String) -> JSONValue {
    ["type": .string(type), "description": .string(description)]
}

private func enumProp(_ values: [String], _ description: String) -> JSONValue {
    ["type": "string", "enum": .array(values.map { .string($0) }), "description": .string(description)]
}

private let allStatuses = FeatureStatus.allCases.map(\.rawValue)

private let idProp = prop(
    "integer", "Feature id. Defaults to $FOREMAN_FEATURE_ID, the feature this session was started on.")

private let projectProp: JSONValue = [
    "type": ["integer", "string"],
    "description": "Project id or name. Defaults to the project whose repo contains the current directory (worktrees count).",
]

private func idsProp(_ description: String) -> JSONValue {
    ["type": "array", "items": ["type": "integer"], "description": .string(description)]
}

private let modelAliases = ClaudeModel.aliases.map { "`\($0)`" }.joined(separator: ", ")

private let efforts = ClaudeEffort.allCases.map(\.rawValue)

/// An effort argument; `clearable` adds "" (clear the setting).
private func effortProp(_ description: String, clearable: Bool) -> JSONValue {
    enumProp(clearable ? efforts + [""] : efforts, description)
}

extension ForemanSession {
    public static let toolSpecs: [ToolSpec] = [
        ToolSpec(
            name: "list_projects",
            description: "List the repos Foreman tracks, with their definition of done and feature counts by status.",
            properties: [:]),
        ToolSpec(
            name: "list_features",
            description: """
                List features as compact rows (id, title, status, priority, project, branch, pr_url, and blocked_by: \
                the blockers not yet done). Without `project`, lists the current repo's features, or every project's \
                if the current directory isn't a tracked repo.
                """,
            properties: [
                "project": projectProp,
                "status": [
                    "anyOf": [
                        enumProp(allStatuses, "One status."),
                        ["type": "array", "items": enumProp(allStatuses, "A status.")],
                    ],
                    "description": "Only features with this status (or any of these statuses).",
                ],
                "unblocked": prop(
                    "boolean", "Only features with no blocker left to finish: every feature they're blocked by is done."),
            ]),
        ToolSpec(
            name: "get_feature",
            description: """
                Everything about one feature: its spec (body), acceptance criteria, status, branch and PR, model and \
                effort overrides, the project's name, repo, model and effort, the notes, the runs (with the model and \
                effort each ran with), the definition of done as markdown, any workflow steps to run, and the features \
                it is blocked by and blocks.
                """,
            properties: ["id": idProp]),
        ToolSpec(
            name: "create_feature",
            description: """
                File a new feature (status idea or ready). Use it for work you discover that is outside the current \
                feature's scope, instead of widening the scope. Defaults to the current repo's project. If the new work \
                needs the current feature merged first, pass blocked_by with the current feature's id.
                """,
            properties: [
                "title": prop("string", "Short imperative title."),
                "body": prop("string", "Markdown spec: what and why, with enough context to start cold."),
                "acceptance": prop("string", "Markdown acceptance criteria."),
                "priority": prop("integer", "Higher is more important. 0 (the default) is normal."),
                "status": enumProp(["idea", "ready"], "idea (default) or ready."),
                "project": projectProp,
                "model": prop(
                    "string",
                    "Claude model for this feature's sessions (\(modelAliases) or a full model id), overriding the project's. Omit to use the project's."),
                "effort": effortProp(
                    "Reasoning effort (`claude --effort`) for this feature's sessions, overriding the project's. Omit to use the project's.",
                    clearable: false),
                "blocked_by": idsProp(
                    "Ids of features (any project) that must be done (merged) before this one starts. Bulk Execute holds it in the queue until then."),
            ],
            required: ["title"]),
        ToolSpec(
            name: "update_feature",
            description: """
                Change a feature's fields and/or status. Status changes are logged automatically, with `note` \
                appended. Moving to review or done must satisfy the project's definition of done: for a pr project, \
                send branch, pr_url and status "review" together in one call once the PR is open. add_blocked_by and \
                remove_blocked_by change which features it waits on.
                """,
            properties: [
                "id": idProp,
                "status": enumProp(allStatuses, "New status."),
                "title": prop("string", "New title."),
                "body": prop("string", "New markdown spec (replaces the old one)."),
                "acceptance": prop("string", "New acceptance criteria (replaces the old ones)."),
                "priority": prop("integer", "New priority."),
                "branch": prop("string", "The git branch the work is on."),
                "pr_url": prop("string", "The pull request URL."),
                "model": prop(
                    "string",
                    "Claude model for this feature's future sessions (\(modelAliases) or a full model id). Empty clears it, back to the project's."),
                "effort": effortProp(
                    "Reasoning effort for this feature's future sessions. Empty clears it, back to the project's.",
                    clearable: true),
                "note": prop(
                    "string",
                    "Why: appended to the status-change note. Without a status change it is added as a plain note."),
                "add_blocked_by": idsProp(
                    "Ids of features that must be done (merged) before this one starts. A loop (a blocker already waiting on this feature) is refused."),
                "remove_blocked_by": idsProp("Ids of features this one should no longer wait on."),
            ]),
        ToolSpec(
            name: "add_note",
            description: """
                Add a note to a feature. Use kind progress at milestones, and question for anything blocking that \
                needs the human (then carry on with what you can, or stop: don't poll, the answer is sent to your session).
                """,
            properties: [
                "id": idProp,
                "body": prop("string", "Markdown text."),
                "kind": enumProp(["note", "progress", "question"], "note (default), progress or question."),
            ],
            required: ["body"]),
        ToolSpec(
            name: "add_project",
            description: "Start tracking a git repo as a Foreman project. Defaults to the current repo's main checkout.",
            properties: [
                "repo_path": prop(
                    "string", "Path inside the repo; its main checkout is recorded. Defaults to the current directory."),
                "name": prop("string", "Display name. Defaults to the repo folder's name."),
            ]),
        ToolSpec(
            name: "get_project",
            description:
                "A project's settings: repo path, worktree use, model and effort, extra claude args, definition of done (done_kind + done_checklist) and parallel cap.",
            properties: [
                "project": prop("string", "Project id or name. Defaults to the current repo's project.")
            ]),
        ToolSpec(
            name: "update_project",
            description: """
                Change a project's settings. Every session Foreman starts on this project is told done_checklist as its \
                definition of done, so write it for this repo: its test/CI commands, PR conventions and base branch. \
                Only the fields passed change.
                """,
            properties: [
                "project": prop("string", "Project id or name. Defaults to the current repo's project."),
                "name": prop("string", "Display name."),
                "use_worktree": prop(
                    "boolean", "Execute passes `--worktree feat-<id>-<slug>` to claude, so each feature gets its own worktree."),
                "model": prop(
                    "string",
                    "Default Claude model for the project's sessions (\(modelAliases) or a full model id). Features can override it. Empty clears it, back to the app's global default."),
                "effort": effortProp(
                    "Default reasoning effort (`claude --effort`) for the project's sessions. Features can override it. Empty clears it, back to the app's global default.",
                    clearable: true),
                "extra_claude_args": prop(
                    "string",
                    "Extra arguments for every claude launch, as typed in a shell (e.g. `--add-dir ../shared`). Set the model and effort with `model` and `effort`, not here. Empty clears them."),
                "done_kind": enumProp(
                    DoneKind.allCases.map(\.rawValue),
                    "pr: review needs an http(s) pr_url and done needs the PR merged. commit: review needs a branch. manual: no checks."),
                "done_checklist": prop(
                    "string", "Markdown checklist quoted to every session as its definition of done. Empty resets to Foreman's default."),
                "max_parallel": prop("integer", "Most sessions bulk Execute runs at once for this project (1-16)."),
            ]),
    ]
}
