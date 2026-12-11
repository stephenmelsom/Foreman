import Foundation
import ForemanStore

/// The `foreman` MCP tools, independent of any MCP transport.
///
/// Owns the store, the process environment (`FOREMAN_FEATURE_ID`, `FOREMAN_SESSION_ID`) and the working
/// directory used to infer the current project. Everything is injectable for tests.
public final class ForemanSession: Sendable {
    public static let featureIdKey = "FOREMAN_FEATURE_ID"
    public static let sessionIdKey = "FOREMAN_SESSION_ID"

    public let store: FeatureStore
    public let environment: [String: String]
    public let cwd: String
    private let git: GitRunner

    public init(
        store: FeatureStore,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        cwd: String = FileManager.default.currentDirectoryPath,
        git: @escaping GitRunner = GitRepo.system
    ) {
        self.store = store
        self.environment = environment
        self.cwd = cwd
        self.git = git
    }

    // MARK: - Identity

    /// `claude:<first 8 chars of $FOREMAN_SESSION_ID>`, or `claude` without one.
    public var author: String {
        let session = environment[Self.sessionIdKey]?.trimmingCharacters(in: .whitespaces) ?? ""
        return session.isEmpty ? "claude" : "claude:\(session.prefix(8))"
    }

    /// `$FOREMAN_FEATURE_ID`, if set. Throws if it is set but isn't a number.
    public func environmentFeatureId() throws -> Int64? {
        guard let raw = environment[Self.featureIdKey]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return nil
        }
        guard let id = Int64(raw) else { throw ToolError("$\(Self.featureIdKey) is \"\(raw)\", not a feature id.") }
        return id
    }

    // MARK: - Projects from the cwd

    /// The main checkout of the repo containing `directory` (default: the session's cwd), if it is in one.
    public func mainCheckout(of directory: String? = nil) -> String? {
        GitRepo.mainCheckout(of: directory ?? cwd, git: git)
    }

    /// The tracked project whose repo contains the cwd, if any.
    public func currentProject() throws -> Project? {
        guard let repo = mainCheckout() else { return nil }
        return try store.project(repoPath: repo)
    }

    // MARK: - Dispatch

    /// Runs tool `name` and returns its result as text (JSON for data). Throws `ToolError` with a message
    /// meant for Claude when the call can't be carried out.
    public func call(name: String, arguments: [String: JSONValue] = [:]) throws -> String {
        guard let spec = Self.toolSpecs.first(where: { $0.name == name }) else {
            throw ToolError("Unknown tool \"\(name)\".")
        }
        let unknown = Set(arguments.keys).subtracting(spec.argumentNames)
        if !unknown.isEmpty {
            let allowed = spec.argumentNames.sorted().joined(separator: ", ")
            throw ToolError(
                "\(name) doesn't take \(unknown.sorted().map { "`\($0)`" }.joined(separator: ", ")). "
                    + (allowed.isEmpty ? "It takes no arguments." : "Arguments: \(allowed)."))
        }
        let args = Arguments(arguments)
        do {
            switch name {
            case "list_projects": return try listProjects()
            case "list_features": return try listFeatures(args)
            case "get_feature": return try getFeature(args)
            case "create_feature": return try createFeature(args)
            case "update_feature": return try updateFeature(args)
            case "add_note": return try addNote(args)
            case "add_project": return try addProject(args)
            case "get_project": return try getProject(args)
            case "update_project": return try updateProject(args)
            default: throw ToolError("Unknown tool \"\(name)\".")
            }
        } catch let error as ToolError {
            throw error
        } catch let error as LocalizedError {
            throw ToolError(error.errorDescription ?? "\(error)")
        } catch {
            throw ToolError("\(error)")
        }
    }

    // MARK: - Tools

    private func listProjects() throws -> String {
        let projects = try store.projects()
        let counts = Dictionary(grouping: try store.features(), by: \.projectId).mapValues { features in
            Dictionary(grouping: features, by: \.status.rawValue).mapValues(\.count)
        }
        let rows = projects.map { p in
            ProjectRow(
                id: p.id ?? 0, name: p.name, repoPath: p.repoPath, doneKind: p.doneKind.rawValue,
                useWorktree: p.useWorktree, maxParallel: p.maxParallel, features: counts[p.id ?? 0] ?? [:])
        }
        return try JSONOutput.lines(rows)
    }

    private func listFeatures(_ args: Arguments) throws -> String {
        let statuses = try args.statuses("status")
        let project: Project?
        if args.has("project") {
            project = try resolveProject(args)
        } else {
            project = try currentProject()
        }
        let projectNames = Dictionary(
            uniqueKeysWithValues: try store.projects().compactMap { p in p.id.map { ($0, p.name) } })
        let unblocked = try args.bool("unblocked") ?? false
        let graph = try store.dependencyGraph()
        var features = try store.features(projectId: project?.id, statuses: statuses)
        if unblocked { features = features.filter { !graph.isBlocked($0.id ?? 0) } }
        let rows = features.map { f in
            let blockers = graph.openBlockers(of: f.id ?? 0) + graph.droppedBlockers(of: f.id ?? 0)
            return FeatureRow(
                id: f.id ?? 0, title: f.title, status: f.status.rawValue, priority: f.priority,
                project: projectNames[f.projectId] ?? "#\(f.projectId)", branch: f.branch, prUrl: f.prUrl,
                blockedBy: blockers.isEmpty ? nil : blockers.sorted())
        }
        let scope = project.map { "project \($0.name)" } ?? "all projects"
        let what = unblocked ? "unblocked features" : "features"
        if rows.isEmpty { return "No \(what) in \(scope)." }
        return (unblocked ? "Unblocked features" : "Features") + " in \(scope):\n" + (try JSONOutput.lines(rows))
    }

    private func getFeature(_ args: Arguments) throws -> String {
        let id = try featureId(args)
        guard let detail = try store.detail(featureId: id) else { throw StoreError.noSuchFeature(id) }
        return try JSONOutput.pretty(FeatureDetailOutput(detail))
    }

    private func createFeature(_ args: Arguments) throws -> String {
        let title = try args.requiredString("title").trimmingCharacters(in: .whitespacesAndNewlines)
        let status = try args.status("status") ?? .idea
        guard status == .idea || status == .ready else {
            throw ToolError("create_feature only takes status idea or ready, not \(status.rawValue).")
        }
        let project: Project
        if args.has("project") {
            project = try resolveProject(args)
        } else if let current = try currentProject() {
            project = current
        } else {
            throw ToolError(
                "The current directory (\(cwd)) isn't in a tracked project. Pass `project`, or track this repo with add_project.")
        }
        let feature = try store.createFeature(
            projectId: project.id!, title: title, body: try args.string("body") ?? "",
            acceptance: try args.string("acceptance") ?? "", status: status,
            priority: Int(try args.int("priority") ?? 0), model: try args.string("model"),
            effort: try args.effort("effort") ?? nil, blockedBy: try args.ids("blocked_by") ?? [], createdBy: "claude")
        return "Created feature #\(feature.id ?? 0) in \(project.name):\n" + (try JSONOutput.pretty(feature))
    }

    private func updateFeature(_ args: Arguments) throws -> String {
        let id = try featureId(args)
        var change = FeatureChange(
            title: try args.string("title"), body: try args.string("body"), acceptance: try args.string("acceptance"),
            status: try args.status("status"), priority: try args.int("priority").map { Int($0) },
            branch: try args.string("branch"), prUrl: try args.string("pr_url"), model: try args.string("model"))
        if let effort = try args.effort("effort") {
            change.effort = effort
            change.clearEffort = effort == nil
        }
        if let title = change.title, title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ToolError("`title` must not be empty.")
        }
        let note = try args.string("note")?.trimmingCharacters(in: .whitespacesAndNewlines)
        change.statusNote = note
        let addBlockers = try args.ids("add_blocked_by") ?? []
        let removeBlockers = try args.ids("remove_blocked_by") ?? []
        let changesFields = change != FeatureChange(statusNote: note) || !(note ?? "").isEmpty
        guard changesFields || !addBlockers.isEmpty || !removeBlockers.isEmpty else {
            throw ToolError(
                "Nothing to update: pass at least one of status, title, body, acceptance, priority, branch, pr_url, model, effort, note, add_blocked_by or remove_blocked_by.")
        }
        guard let before = try store.feature(id: id) else { throw StoreError.noSuchFeature(id) }
        // Dependencies first: adding or removing one twice changes nothing, so a call retried after a refused status
        // change is harmless.
        for blocker in removeBlockers { try store.removeDependency(featureId: id, blockedBy: blocker, author: author) }
        for blocker in addBlockers { try store.addDependency(featureId: id, blockedBy: blocker, author: author) }
        // With no status change the store keeps `statusNote` as a plain note.
        let after = changesFields ? try store.updateFeature(id: id, change, author: author, enforceContract: true) : before
        var summary = "Updated feature #\(id)"
        if after.status != before.status { summary += " (\(before.status.rawValue) → \(after.status.rawValue))" }
        if !addBlockers.isEmpty || !removeBlockers.isEmpty {
            let blockers = try store.dependencyGraph().blockers(of: id)
            summary += blockers.isEmpty ? ". Blocked by nothing" : ". Blocked by \(BlockerList.text(blockers))"
        }
        return summary + ":\n" + (try JSONOutput.pretty(after))
    }

    private func addNote(_ args: Arguments) throws -> String {
        let id = try featureId(args)
        let body = try args.requiredString("body")
        let kind: NoteKind
        switch try args.string("kind")?.trimmingCharacters(in: .whitespaces).lowercased() {
        case nil, "note": kind = .note
        case "progress": kind = .progress
        case "question": kind = .question
        case let other?:
            throw ToolError("`kind`: unknown note kind \"\(other)\". Valid kinds: note, progress, question.")
        }
        let note = try store.addNote(featureId: id, author: author, kind: kind, body: body)
        return "Added \(kind.rawValue) #\(note.id ?? 0) to feature #\(id) as \(author)."
    }

    private func addProject(_ args: Arguments) throws -> String {
        let repo: String
        if let given = try args.string("repo_path")?.trimmingCharacters(in: .whitespaces), !given.isEmpty {
            let path = FeatureStore.normalise(given.hasPrefix("/") || given.hasPrefix("~")
                ? given : (cwd as NSString).appendingPathComponent(given))
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                throw ToolError("\(path) isn't a directory.")
            }
            repo = mainCheckout(of: path) ?? path
        } else {
            guard let main = mainCheckout() else {
                throw ToolError("The current directory (\(cwd)) isn't in a git repository. Pass `repo_path`.")
            }
            repo = main
        }
        let normalised = FeatureStore.normalise(repo)
        if let existing = try store.project(repoPath: normalised) {
            throw ToolError("\(normalised) is already tracked as project \"\(existing.name)\" (id \(existing.id ?? 0)).")
        }
        let given = try args.string("name")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = given.isEmpty ? URL(fileURLWithPath: normalised).lastPathComponent : given
        let project = try store.addProject(Project(name: name, repoPath: normalised))
        return "Added project \"\(project.name)\" (id \(project.id ?? 0)):\n" + (try JSONOutput.pretty(project))
    }

    private func getProject(_ args: Arguments) throws -> String {
        let project = try projectArgumentOrCurrent(args)
        return try JSONOutput.pretty(project)
    }

    private func updateProject(_ args: Arguments) throws -> String {
        var project = try projectArgumentOrCurrent(args)
        var changed: [String] = []
        if let name = try args.string("name")?.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard !name.isEmpty else { throw ToolError("`name` must not be empty.") }
            project.name = name
            changed.append("name")
        }
        if let useWorktree = try args.bool("use_worktree") {
            project.useWorktree = useWorktree
            changed.append("use_worktree")
        }
        if let model = try args.string("model") {
            project.model = ClaudeModel.normalise(model)
            changed.append("model")
        }
        if let effort = try args.effort("effort") {
            project.effort = effort
            changed.append("effort")
        }
        if let extra = try args.string("extra_claude_args") {
            project.extraClaudeArgs = extra.trimmingCharacters(in: .whitespacesAndNewlines)
            changed.append("extra_claude_args")
        }
        if let raw = try args.string("done_kind") {
            guard let kind = DoneKind(rawValue: raw.trimmingCharacters(in: .whitespaces).lowercased()) else {
                let valid = DoneKind.allCases.map(\.rawValue).joined(separator: ", ")
                throw ToolError("`done_kind`: unknown kind \"\(raw)\". Valid kinds: \(valid).")
            }
            project.doneKind = kind
            changed.append("done_kind")
        }
        if let checklist = try args.string("done_checklist") {
            let trimmed = checklist.trimmingCharacters(in: .whitespacesAndNewlines)
            project.doneChecklist = trimmed.isEmpty ? Project.defaultDoneChecklist : trimmed
            changed.append("done_checklist")
        }
        if let cap = try args.int("max_parallel") {
            guard (1...16).contains(cap) else { throw ToolError("`max_parallel` must be between 1 and 16.") }
            project.maxParallel = Int(cap)
            changed.append("max_parallel")
        }
        guard !changed.isEmpty else {
            throw ToolError(
                "Nothing to update: pass at least one of name, use_worktree, model, effort, extra_claude_args, done_kind, done_checklist or max_parallel.")
        }
        try store.updateProject(project)
        var summary = "Updated project \"\(project.name)\" (\(changed.joined(separator: ", ")))"
        let shadowed = ClaudeOptions.settingOptions.filter { ClaudeOptions.contains($0, in: project.extraClaudeArgs) }
        if !shadowed.isEmpty {
            let list = shadowed.joined(separator: " and ")
            summary += ". Note: extra_claude_args has \(list); Execute drops it whenever the matching setting is set "
                + "(feature, batch, project or global), so prefer `model`/`effort`"
        }
        return summary + ":\n" + (try JSONOutput.pretty(project))
    }

    /// The project named by `project`, or the current directory's.
    private func projectArgumentOrCurrent(_ args: Arguments) throws -> Project {
        if args.has("project") { return try resolveProject(args) }
        if let current = try currentProject() { return current }
        throw ToolError(
            "The current directory (\(cwd)) isn't in a tracked project. Pass `project`, or track this repo with add_project.")
    }

    // MARK: - Argument resolution

    /// `id`, or `$FOREMAN_FEATURE_ID`.
    private func featureId(_ args: Arguments) throws -> Int64 {
        if let id = try args.int("id") { return id }
        if let id = try environmentFeatureId() { return id }
        throw ToolError(
            "No feature id: pass `id` (this session wasn't started on a feature, so $\(Self.featureIdKey) isn't set).")
    }

    /// The project named by `project`: an id (number or numeric string) or a name (case-insensitive).
    private func resolveProject(_ args: Arguments) throws -> Project {
        let projects = try store.projects()
        let known = projects.isEmpty
            ? "No projects are tracked yet; add one with add_project."
            : "Projects: " + projects.map { "\($0.name) (id \($0.id ?? 0))" }.joined(separator: ", ") + "."
        guard let value = args.values["project"] else { throw ToolError("`project` is required.") }
        switch value {
        case .int, .double:
            let id = try args.int("project")!
            if let p = projects.first(where: { $0.id == id }) { return p }
            throw ToolError("No project with id \(id). \(known)")
        case .string(let raw):
            let name = raw.trimmingCharacters(in: .whitespaces)
            if let p = projects.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return p }
            if let id = Int64(name), let p = projects.first(where: { $0.id == id }) { return p }
            throw ToolError("No project named \"\(name)\". \(known)")
        default:
            throw ToolError("`project` must be a project id or name, not \(value.typeName).")
        }
    }
}

// MARK: - Output shapes

struct ProjectRow: Encodable {
    let id: Int64
    let name: String
    let repoPath: String
    let doneKind: String
    let useWorktree: Bool
    let maxParallel: Int
    let features: [String: Int]

    enum CodingKeys: String, CodingKey {
        case id, name, features
        case repoPath = "repo_path"
        case doneKind = "done_kind"
        case useWorktree = "use_worktree"
        case maxParallel = "max_parallel"
    }
}

struct FeatureRow: Encodable {
    let id: Int64
    let title: String
    let status: String
    let priority: Int
    let project: String
    let branch: String?
    let prUrl: String?
    /// Blockers that aren't done (open or dropped). Nil (omitted) when there are none.
    let blockedBy: [Int64]?

    enum CodingKeys: String, CodingKey {
        case id, title, status, priority, project, branch
        case prUrl = "pr_url"
        case blockedBy = "blocked_by"
    }
}

struct FeatureDetailOutput: Encodable {
    struct ProjectInfo: Encodable {
        let id: Int64
        let name: String
        let repoPath: String
        let doneKind: String
        let model: String?
        let effort: ClaudeEffort?
        let subagents: SubagentPolicy?
        enum CodingKeys: String, CodingKey {
            case id, name, model, effort, subagents
            case repoPath = "repo_path"
            case doneKind = "done_kind"
        }
    }

    let feature: Feature
    let project: ProjectInfo
    let doneContract: String
    /// Nil (omitted) without steps.
    let workflowSteps: String?
    let notes: [Note]
    let runs: [Run]
    /// The features this one waits on (omitted when none). It can start once all are done.
    let blockedBy: [FeatureRef]?
    /// The features waiting on this one (omitted when none).
    let blocks: [FeatureRef]?

    init(_ detail: FeatureDetail) {
        feature = detail.feature
        project = ProjectInfo(
            id: detail.project.id ?? 0, name: detail.project.name, repoPath: detail.project.repoPath,
            doneKind: detail.project.doneKind.rawValue, model: detail.project.model,
            effort: detail.project.effort, subagents: detail.project.subagents)
        doneContract = detail.contract.markdown
        workflowSteps = Workflow.markdown(detail.workflow, enforced: detail.contract.enforceSteps)
        notes = detail.notes
        runs = detail.runs
        blockedBy = detail.blockedBy.isEmpty ? nil : detail.blockedBy
        blocks = detail.blocks.isEmpty ? nil : detail.blocks
    }

    enum CodingKeys: String, CodingKey {
        case feature, project, notes, runs, blocks
        case blockedBy = "blocked_by"
        case doneContract = "done_contract"
        case workflowSteps = "workflow_steps"
    }
}

enum BlockerList {
    /// `#3, #4`.
    static func text(_ ids: [Int64]) -> String { ids.map { "#\($0)" }.joined(separator: ", ") }
}

enum JSONOutput {
    private static func encoder(pretty: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func pretty<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try encoder(pretty: true).encode(value), as: UTF8.self)
    }

    /// A JSON array with one compact element per line.
    static func lines<T: Encodable>(_ values: [T]) throws -> String {
        let enc = encoder(pretty: false)
        let items = try values.map { String(decoding: try enc.encode($0), as: UTF8.self) }
        return items.isEmpty ? "[]" : "[\n" + items.joined(separator: ",\n") + "\n]"
    }
}
