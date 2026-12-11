import Foundation
import GRDB

/// The Foreman database. One `FeatureStore` per process; the app and every `foreman-mcp` process open the same file.
///
/// WAL mode plus a busy timeout lets several processes write safely (GRDB opens every write as IMMEDIATE).
/// Writes made by another process are not observed here: use `ChangeWatcher` for that.
public final class FeatureStore: Sendable {
    public let path: String
    public let dbPool: DatabasePool

    /// Opens (creating if needed) the database at `path` and migrates it.
    public init(path: String) throws {
        self.path = path
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.busyMode = .timeout(5)
        config.foreignKeysEnabled = true
        dbPool = try DatabasePool(path: path, configuration: config)
        do {
            try Self.migrator.migrate(dbPool)
        } catch {
            // Another process (the app, or another foreman-mcp) may have run the same migration first: retry once,
            // which skips what it applied.
            try Self.migrator.migrate(dbPool)
        }
    }

    /// Opens the database at `DatabaseLocation.path()` (`$FOREMAN_DB`, or Application Support).
    public static func openDefault() throws -> FeatureStore {
        try FeatureStore(path: DatabaseLocation.path())
    }

    // MARK: - Schema

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: "projects") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull()
                t.column("repo_path", .text).notNull().unique()
                t.column("use_worktree", .boolean).notNull().defaults(to: true)
                t.column("extra_claude_args", .text).notNull().defaults(to: "")
                t.column("done_kind", .text).notNull().defaults(to: DoneKind.pr.rawValue)
                t.column("done_checklist", .text).notNull().defaults(to: Project.defaultDoneChecklist)
                t.column("max_parallel", .integer).notNull().defaults(to: 4)
                t.column("created_at", .datetime).notNull()
            }
            try db.create(table: "features") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("project_id", .integer).notNull().indexed().references("projects", onDelete: .cascade)
                t.column("title", .text).notNull()
                t.column("body", .text).notNull().defaults(to: "")
                t.column("acceptance", .text).notNull().defaults(to: "")
                t.column("status", .text).notNull().defaults(to: FeatureStatus.idea.rawValue).indexed()
                t.column("priority", .integer).notNull().defaults(to: 0)
                t.column("branch", .text)
                t.column("pr_url", .text)
                t.column("pr_state", .text)
                t.column("created_by", .text).notNull().defaults(to: "user")
                t.column("created_at", .datetime).notNull()
                t.column("updated_at", .datetime).notNull()
            }
            try db.create(table: "notes") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("feature_id", .integer).notNull().indexed().references("features", onDelete: .cascade)
                t.column("author", .text).notNull()
                t.column("kind", .text).notNull().defaults(to: NoteKind.note.rawValue)
                t.column("body", .text).notNull()
                t.column("created_at", .datetime).notNull()
            }
            try db.create(table: "runs") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("feature_id", .integer).notNull().indexed().references("features", onDelete: .cascade)
                t.column("session_id", .text).notNull()
                t.column("worktree_name", .text)
                t.column("working_directory", .text).notNull()
                t.column("ghostty_terminal_id", .text)
                t.column("started_at", .datetime).notNull()
            }
        }
        migrator.registerMigration("v2-run-ended-at") { db in
            try db.alter(table: "runs") { t in
                t.add(column: "ended_at", .datetime)
            }
        }
        migrator.registerMigration("v3-model-effort") { db in
            for table in ["projects", "features", "runs"] {
                try db.alter(table: table) { t in
                    t.add(column: "model", .text)
                    t.add(column: "effort", .text)
                }
            }
            // A `--model` or `--effort` typed into a project's extra args moves to the new field, when the shell would
            // have taken it literally (and, for effort, it is a valid level). Others stay put; Project Settings warns.
            let rows = try Row.fetchAll(db, sql: "SELECT id, extra_claude_args FROM projects")
            for row in rows {
                let id: Int64 = row["id"]
                var extra: String = row["extra_claude_args"]
                var model: String?
                var effort: ClaudeEffort?
                let foundModel = ClaudeOptions.extract("--model", fromExtraArgs: extra)
                if let value = foundModel.value, foundModel.isLiteral {
                    model = value
                    extra = foundModel.remaining
                }
                let foundEffort = ClaudeOptions.extract("--effort", fromExtraArgs: extra)
                if foundEffort.isLiteral, let value = try? ClaudeEffort.parse(foundEffort.value) {
                    effort = value
                    extra = foundEffort.remaining
                }
                guard model != nil || effort != nil else { continue }
                try db.execute(
                    sql: "UPDATE projects SET model = ?, effort = ?, extra_claude_args = ? WHERE id = ?",
                    arguments: [model, effort?.rawValue, extra, id])
            }
        }
        migrator.registerMigration("v4-worktree-cleanup") { db in
            try db.alter(table: "projects") { t in
                t.add(column: "clean_up_on_merge", .boolean).notNull().defaults(to: false)
                t.add(column: "delete_merged_branch", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v5-merge-defaults") { db in
            try db.alter(table: "projects") { t in
                t.add(column: "merge_method", .text)
                t.add(column: "merge_deletes_branch", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v6-pr-checks-review") { db in
            try db.alter(table: "features") { t in
                t.add(column: "pr_checks", .text)
                t.add(column: "pr_review_decision", .text)
            }
            try db.alter(table: "projects") { t in
                t.add(column: "send_back_on_failure", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v7-subagents") { db in
            for table in ["projects", "features", "runs"] {
                try db.alter(table: table) { t in
                    t.add(column: "subagents", .text)
                }
            }
            try db.alter(table: "projects") { t in
                t.add(column: "custom_agents", .text).notNull().defaults(to: "")
                t.add(column: "main_agent", .text)
            }
        }
        migrator.registerMigration("v8-run-usage") { db in
            try db.alter(table: "runs") { t in
                t.add(column: "usage", .text)
            }
        }
        migrator.registerMigration("v9-pr-conflicts") { db in
            try db.alter(table: "features") { t in
                t.add(column: "pr_conflicting", .boolean)
            }
            try db.alter(table: "projects") { t in
                t.add(column: "resolve_conflicts", .boolean).notNull().defaults(to: true)
            }
        }
        migrator.registerMigration("v10-note-replies") { db in
            try db.alter(table: "notes") { t in
                t.add(column: "reply_to", .integer)
            }
            try db.create(index: "notes_on_reply_to", on: "notes", columns: ["reply_to"])
        }
        migrator.registerMigration("v11-workflow-steps") { db in
            try db.alter(table: "projects") { t in
                t.add(column: "workflow_steps", .text).notNull().defaults(to: "[]")
                t.add(column: "enforce_steps", .boolean).notNull().defaults(to: false)
                t.add(column: "disable_slash_commands", .boolean).notNull().defaults(to: false)
            }
            try db.alter(table: "features") { t in
                t.add(column: "step_overrides", .text)
            }
        }
        migrator.registerMigration("v12-feature-dependencies") { db in
            try db.create(table: "feature_dependencies") { t in
                t.column("feature_id", .integer).notNull().references("features", onDelete: .cascade)
                t.column("blocked_by", .integer).notNull().indexed().references("features", onDelete: .cascade)
                t.column("created_at", .datetime).notNull()
                t.primaryKey(["feature_id", "blocked_by"])
                t.check(sql: "feature_id != blocked_by")
            }
        }
        return migrator
    }

    // MARK: - Projects

    public func projects() throws -> [Project] {
        try dbPool.read { db in
            try Project.order(Column("name").collating(.localizedCaseInsensitiveCompare)).fetchAll(db)
        }
    }

    public func project(id: Int64) throws -> Project? {
        try dbPool.read { db in try Project.fetchOne(db, key: id) }
    }

    /// The project whose `repoPath` is `repoPath` after standardising both (trailing slashes, `..`, symlinks).
    public func project(repoPath: String) throws -> Project? {
        let wanted = Self.normalise(repoPath)
        return try projects().first { Self.normalise($0.repoPath) == wanted }
    }

    /// Inserts a project. `repoPath` is stored normalised. Throws `StoreError.duplicateProject` if it's already tracked.
    @discardableResult
    public func addProject(_ project: Project) throws -> Project {
        var project = project
        project.repoPath = Self.normalise(project.repoPath)
        project.model = ClaudeModel.normalise(project.model)
        project.workflowSteps = WorkflowStep.normalise(project.workflowSteps)
        if try self.project(repoPath: project.repoPath) != nil { throw StoreError.duplicateProject(project.repoPath) }
        return try dbPool.write { db in
            try project.insert(db)
            return project
        }
    }

    /// Saves every field of `project`. A blank `model` or `mainAgent` is stored as nil. Throws `CustomAgents.Invalid`
    /// (and saves nothing) if `customAgents` isn't valid.
    public func updateProject(_ project: Project) throws {
        var project = project
        try CustomAgents.validate(project.customAgents)
        project.model = ClaudeModel.normalise(project.model)
        project.mainAgent = ClaudeModel.normalise(project.mainAgent)
        project.workflowSteps = WorkflowStep.normalise(project.workflowSteps)
        try dbPool.write { db in try project.update(db) }
    }

    /// Deletes the project and (cascading) its features, notes and runs.
    public func deleteProject(id: Int64) throws {
        _ = try dbPool.write { db in try Project.deleteOne(db, key: id) }
    }

    // MARK: - Features

    /// Features, filtered by project and/or status, sorted by status (`FeatureStatus.displayOrder`),
    /// then priority (high first), then id.
    public func features(projectId: Int64? = nil, statuses: Set<FeatureStatus>? = nil) throws -> [Feature] {
        let all = try dbPool.read { db in
            var request = Feature.all()
            if let projectId { request = request.filter(Column("project_id") == projectId) }
            if let statuses { request = request.filter(statuses.map(\.rawValue).contains(Column("status"))) }
            return try request.fetchAll(db)
        }
        return all.sorted { a, b in
            if a.status.sortRank != b.status.sortRank { return a.status.sortRank < b.status.sortRank }
            if a.priority != b.priority { return a.priority > b.priority }
            return (a.id ?? 0) < (b.id ?? 0)
        }
    }

    public func feature(id: Int64) throws -> Feature? {
        try dbPool.read { db in try Feature.fetchOne(db, key: id) }
    }

    @discardableResult
    public func createFeature(
        projectId: Int64,
        title: String,
        body: String = "",
        acceptance: String = "",
        status: FeatureStatus = .idea,
        priority: Int = 0,
        model: String? = nil,
        effort: ClaudeEffort? = nil,
        subagents: SubagentPolicy? = nil,
        blockedBy: [Int64] = [],
        createdBy: String = "user"
    ) throws -> Feature {
        let now = Date()
        var feature = Feature(
            projectId: projectId, title: title, body: body, acceptance: acceptance, status: status,
            priority: priority, model: ClaudeModel.normalise(model), effort: effort, subagents: subagents,
            createdBy: createdBy,
            createdAt: now, updatedAt: now)
        return try dbPool.write { db in
            guard try Project.exists(db, key: projectId) else { throw StoreError.noSuchProject(projectId) }
            try feature.insert(db)
            for blocker in Set(blockedBy).sorted() {
                // A new feature has no dependents, so it can't close a loop.
                guard let other = try Feature.fetchOne(db, key: blocker) else { throw StoreError.noSuchFeature(blocker) }
                try FeatureDependency(featureId: feature.id!, blockedBy: blocker, createdAt: now).insert(db)
                var note = Note(
                    featureId: feature.id!, author: createdBy, body: Self.blockedNote(other), createdAt: now)
                try note.insert(db)
            }
            return feature
        }
    }

    /// Applies `change` to feature `id` in one transaction and returns the result.
    ///
    /// A status change appends a `status` note by `author` (with `change.statusNote` appended, if any). Without a
    /// status change, a non-empty `statusNote` is kept as a plain `note`.
    /// With `enforceContract`, moving into `review`/`done` checks the project's `DoneContract` against the
    /// feature *after* the change, so one call may set `prUrl` and `status: review` together.
    /// `onlyIf` is checked against the current row inside the same transaction; when it returns false nothing is
    /// written and `StoreError.precondition` is thrown (for automation acting on data it read earlier).
    @discardableResult
    public func updateFeature(
        id: Int64,
        _ change: FeatureChange,
        author: String,
        enforceContract: Bool = true,
        onlyIf: (@Sendable (Feature) -> Bool)? = nil
    ) throws -> Feature {
        try dbPool.write { db in
            guard var feature = try Feature.fetchOne(db, key: id) else { throw StoreError.noSuchFeature(id) }
            if let onlyIf, !onlyIf(feature) { throw StoreError.precondition(id) }
            let oldStatus = feature.status
            change.apply(to: &feature)
            if feature.status != oldStatus, enforceContract,
                let project = try Project.fetchOne(db, key: feature.projectId)
            {
                let contract = DoneContract(project: project, feature: feature)
                try contract.validate(moving: feature, to: feature.status)
                let notes = try Note.filter(Column("feature_id") == id).fetchAll(db)
                try contract.validateSteps(notes: notes, from: oldStatus, to: feature.status)
            }
            feature.updatedAt = Date()
            try feature.update(db)
            if feature.status != oldStatus {
                var text = "\(oldStatus.title) → \(feature.status.title)"
                if let extra = change.statusNote?.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty {
                    text += ": \(extra)"
                }
                var note = Note(featureId: id, author: author, kind: .status, body: text)
                try note.insert(db)
            } else if let extra = change.statusNote?.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty {
                var note = Note(featureId: id, author: author, kind: .note, body: extra)
                try note.insert(db)
            }
            return feature
        }
    }

    public func deleteFeature(id: Int64) throws {
        _ = try dbPool.write { db in try Feature.deleteOne(db, key: id) }
    }

    /// Everything about a feature, or nil if it doesn't exist.
    public func detail(featureId: Int64) throws -> FeatureDetail? {
        try dbPool.read { db in
            guard let feature = try Feature.fetchOne(db, key: featureId),
                let project = try Project.fetchOne(db, key: feature.projectId)
            else { return nil }
            let notes = try Note.filter(Column("feature_id") == featureId).order(Column("created_at"), Column("id")).fetchAll(db)
            let runs = try Run.filter(Column("feature_id") == featureId).order(Column("started_at"), Column("id")).fetchAll(db)
            let blockedBy = try Feature.fetchAll(
                db,
                sql: "SELECT f.* FROM features f JOIN feature_dependencies d ON d.blocked_by = f.id WHERE d.feature_id = ? ORDER BY f.id",
                arguments: [featureId])
            let blocks = try Feature.fetchAll(
                db,
                sql: "SELECT f.* FROM features f JOIN feature_dependencies d ON d.feature_id = f.id WHERE d.blocked_by = ? ORDER BY f.id",
                arguments: [featureId])
            return FeatureDetail(
                feature: feature, project: project, notes: notes, runs: runs, blockedBy: blockedBy.map(FeatureRef.init),
                blocks: blocks.map(FeatureRef.init))
        }
    }

    // MARK: - Dependencies

    /// Every "blocked by" edge, with every feature's status, read together.
    public func dependencyGraph() throws -> DependencyGraph {
        try dbPool.read { db in try Self.dependencyGraph(db) }
    }

    private static func dependencyGraph(_ db: Database) throws -> DependencyGraph {
        let edges = try FeatureDependency.fetchAll(db).map { (featureId: $0.featureId, blockedBy: $0.blockedBy) }
        var statuses: [Int64: FeatureStatus] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, status FROM features") {
            if let id: Int64 = row["id"], let raw: String = row["status"], let status = FeatureStatus(rawValue: raw) {
                statuses[id] = status
            }
        }
        return DependencyGraph(edges: edges, statuses: statuses)
    }

    /// Makes feature `featureId` wait on feature `blocker`, and notes it on `featureId` (authored by `author`).
    /// Adding an edge that exists changes nothing and returns false.
    ///
    /// Throws `StoreError.noSuchFeature` if either is missing, `.selfDependency` for a feature blocking itself and
    /// `.dependencyCycle` if `blocker` already waits (directly or not) on `featureId`. Then nothing is written.
    @discardableResult
    public func addDependency(featureId: Int64, blockedBy blocker: Int64, author: String) throws -> Bool {
        try dbPool.write { db in
            guard try Feature.exists(db, key: featureId) else { throw StoreError.noSuchFeature(featureId) }
            guard let other = try Feature.fetchOne(db, key: blocker) else { throw StoreError.noSuchFeature(blocker) }
            if featureId == blocker { throw StoreError.selfDependency(featureId) }
            let graph = try Self.dependencyGraph(db)
            if graph.blockers(of: featureId).contains(blocker) { return false }
            if graph.wouldCreateCycle(featureId: featureId, blockedBy: blocker) {
                throw StoreError.dependencyCycle(featureId: featureId, blockedBy: blocker)
            }
            try FeatureDependency(featureId: featureId, blockedBy: blocker).insert(db)
            var note = Note(featureId: featureId, author: author, body: Self.blockedNote(other))
            try note.insert(db)
            return true
        }
    }

    /// Stops feature `featureId` waiting on feature `blocker`, and notes it. Returns false (writing nothing) if it
    /// didn't.
    @discardableResult
    public func removeDependency(featureId: Int64, blockedBy blocker: Int64, author: String) throws -> Bool {
        try dbPool.write { db in
            try db.execute(
                sql: "DELETE FROM feature_dependencies WHERE feature_id = ? AND blocked_by = ?",
                arguments: [featureId, blocker])
            guard db.changesCount > 0 else { return false }
            let title = try Feature.fetchOne(db, key: blocker).map { " \($0.title)" } ?? ""
            var note = Note(featureId: featureId, author: author, body: "No longer blocked by #\(blocker)\(title).")
            try note.insert(db)
            return true
        }
    }

    private static func blockedNote(_ blocker: Feature) -> String {
        "Blocked by #\(blocker.id ?? 0) \(blocker.title)."
    }

    // MARK: - Notes

    public func notes(featureId: Int64) throws -> [Note] {
        try dbPool.read { db in
            try Note.filter(Column("feature_id") == featureId).order(Column("created_at"), Column("id")).fetchAll(db)
        }
    }

    @discardableResult
    public func addNote(featureId: Int64, author: String, kind: NoteKind = .note, body: String) throws -> Note {
        var note = Note(featureId: featureId, author: author, kind: kind, body: body)
        return try dbPool.write { db in
            guard try Feature.exists(db, key: featureId) else { throw StoreError.noSuchFeature(featureId) }
            try note.insert(db)
            return note
        }
    }

    /// The newest note time per feature: drives the list's "recent activity" dot.
    public func lastNoteDates() throws -> [Int64: Date] {
        try dbPool.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT feature_id, MAX(created_at) AS last FROM notes GROUP BY feature_id")
            var out: [Int64: Date] = [:]
            for row in rows {
                if let id: Int64 = row["feature_id"], let date: Date = row["last"] { out[id] = date }
            }
            return out
        }
    }

    // MARK: - Questions

    /// Question notes (`q`) of features that aren't done or dropped, with no reply.
    private static let unansweredSQL = """
        SELECT q.* FROM notes q JOIN features f ON f.id = q.feature_id
        WHERE q.kind = 'question' AND f.status NOT IN ('done', 'dropped')
            AND NOT EXISTS (SELECT 1 FROM notes r WHERE r.reply_to = q.id)
            AND NOT EXISTS (
                SELECT 1 FROM notes u
                WHERE u.feature_id = q.feature_id AND u.author = 'user' AND u.id > q.id AND u.reply_to IS NULL)
        """

    /// What waits on the user: for each open feature, its latest question, keyed by feature id, unless it has a reply
    /// or a `user` note (typed in the app, or a status change the user made) came after it. A reply to an older
    /// question doesn't count for a newer one.
    public func openQuestions() throws -> [Int64: Note] {
        let latestOnly = " AND q.id = (SELECT MAX(l.id) FROM notes l WHERE l.feature_id = q.feature_id AND l.kind = 'question')"
        let notes = try dbPool.read { db in try Note.fetchAll(db, sql: Self.unansweredSQL + latestOnly) }
        return Dictionary(notes.map { ($0.featureId, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// Every unanswered question newer than note `id`, oldest first.
    public func unansweredQuestions(after id: Int64) throws -> [Note] {
        try dbPool.read { db in
            try Note.fetchAll(db, sql: Self.unansweredSQL + " AND q.id > ? ORDER BY q.id", arguments: [id])
        }
    }

    /// The newest note's id (0 without notes). Ids only grow, so it marks "everything up to now".
    public func lastNoteId() throws -> Int64 {
        try dbPool.read { db in try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM notes") ?? 0 }
    }

    /// Adds `body` as the reply to question note `questionId`. Throws `StoreError.noSuchQuestion`, or
    /// `StoreError.alreadyAnswered` if it has a reply (so a question is answered once).
    @discardableResult
    public func answerQuestion(noteId questionId: Int64, author: String, body: String) throws -> Note {
        try dbPool.write { db in
            guard let question = try Note.fetchOne(db, key: questionId), question.kind == .question else {
                throw StoreError.noSuchQuestion(questionId)
            }
            guard try Note.filter(Column("reply_to") == questionId).fetchCount(db) == 0 else {
                throw StoreError.alreadyAnswered(questionId)
            }
            var reply = Note(featureId: question.featureId, author: author, body: body, replyTo: questionId)
            try reply.insert(db)
            return reply
        }
    }

    // MARK: - Runs

    public func runs(featureId: Int64) throws -> [Run] {
        try dbPool.read { db in
            try Run.filter(Column("feature_id") == featureId).order(Column("started_at"), Column("id")).fetchAll(db)
        }
    }

    /// Every feature's most recent run.
    public func latestRuns() throws -> [Int64: Run] {
        let all = try dbPool.read { db in try Run.order(Column("started_at"), Column("id")).fetchAll(db) }
        var out: [Int64: Run] = [:]
        for run in all { out[run.featureId] = run }
        return out
    }

    /// Every run of every feature, oldest first.
    public func allRuns() throws -> [Run] {
        try dbPool.read { db in try Run.order(Column("started_at"), Column("id")).fetchAll(db) }
    }

    /// Stores what run `runId` used. Touches no other column.
    public func setUsage(runId: Int64, _ usage: RunUsage) throws {
        let json = String(decoding: try JSONEncoder().encode(usage), as: UTF8.self)
        try dbPool.write { db in
            try db.execute(sql: "UPDATE runs SET usage = ? WHERE id = ?", arguments: [json, runId])
        }
    }

    @discardableResult
    public func addRun(_ run: Run) throws -> Run {
        var run = run
        return try dbPool.write { db in
            try run.insert(db)
            return run
        }
    }

    public func setTerminalId(runId: Int64, terminalId: String?) throws {
        try dbPool.write { db in
            try db.execute(sql: "UPDATE runs SET ghostty_terminal_id = ? WHERE id = ?", arguments: [terminalId, runId])
        }
    }

    /// Records that run `runId`'s terminal is gone, once: if the run is already marked ended (by an earlier poll, or
    /// another app instance) nothing is written and nil is returned. Otherwise sets `endedAt` and, if the feature is
    /// still `in_progress`, adds a `note` by `author` with `body` in the same transaction, and returns that note.
    /// If it isn't, the note is `otherwise` (none if nil).
    @discardableResult
    public func endRun(
        runId: Int64, at date: Date = Date(), author: String, noteIfInProgress body: String,
        otherwise: String? = nil
    ) throws -> Note? {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE runs SET ended_at = ? WHERE id = ? AND ended_at IS NULL", arguments: [date, runId])
            guard db.changesCount > 0, let run = try Run.fetchOne(db, key: runId),
                let feature = try Feature.fetchOne(db, key: run.featureId),
                let text = feature.status == .inProgress ? body : otherwise
            else { return nil }
            var note = Note(featureId: run.featureId, author: author, kind: .note, body: text, createdAt: date)
            try note.insert(db)
            return note
        }
    }

    // MARK: - Helpers

    /// Standardised absolute path without a trailing slash, symlinks resolved.
    public static func normalise(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        var url = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
        if url.path.count > 1, url.path.hasSuffix("/") { url = url.deletingLastPathComponent() }
        return url.path
    }
}

/// A partial update to a feature. Nil fields are left alone; `clear…` flags set optional fields to nil.
public struct FeatureChange: Sendable, Equatable {
    public var title: String?
    public var body: String?
    public var acceptance: String?
    public var status: FeatureStatus?
    public var priority: Int?
    public var branch: String?
    public var prUrl: String?
    public var prState: PRState?
    /// The PR's checks rollup, review decision and conflict state (all are written, nil ones too).
    public var prSignals: PRSignals?
    /// The feature's model override. A blank string clears it (back to the project's).
    public var model: String?
    /// The feature's effort override.
    public var effort: ClaudeEffort?
    /// The feature's subagent policy override.
    public var subagents: SubagentPolicy?
    /// The feature's added and skipped workflow steps, replacing both lists. Empty ones clear them.
    public var stepOverrides: StepOverrides?
    public var clearBranch = false
    public var clearPR = false
    /// Clears the effort override (back to the project's). `effort`, if also set, wins.
    public var clearEffort = false
    /// Clears the subagent policy override (back to the project's). `subagents`, if also set, wins.
    public var clearSubagents = false
    /// Appended to the automatic status note (e.g. "changes requested: …").
    public var statusNote: String?

    public init(
        title: String? = nil, body: String? = nil, acceptance: String? = nil, status: FeatureStatus? = nil,
        priority: Int? = nil, branch: String? = nil, prUrl: String? = nil, prState: PRState? = nil,
        prSignals: PRSignals? = nil, model: String? = nil, effort: ClaudeEffort? = nil,
        subagents: SubagentPolicy? = nil, stepOverrides: StepOverrides? = nil, clearBranch: Bool = false, clearPR: Bool = false,
        clearEffort: Bool = false, clearSubagents: Bool = false, statusNote: String? = nil
    ) {
        self.model = model
        self.effort = effort
        self.subagents = subagents
        self.stepOverrides = stepOverrides
        self.clearEffort = clearEffort
        self.clearSubagents = clearSubagents
        self.title = title
        self.body = body
        self.acceptance = acceptance
        self.status = status
        self.priority = priority
        self.branch = branch
        self.prUrl = prUrl
        self.prState = prState
        self.prSignals = prSignals
        self.clearBranch = clearBranch
        self.clearPR = clearPR
        self.statusNote = statusNote
    }

    public func apply(to feature: inout Feature) {
        if let title { feature.title = title }
        if let body { feature.body = body }
        if let acceptance { feature.acceptance = acceptance }
        if let status { feature.status = status }
        if let priority { feature.priority = priority }
        if let model { feature.model = ClaudeModel.normalise(model) }
        if clearEffort { feature.effort = nil }
        if let effort { feature.effort = effort }
        if clearSubagents { feature.subagents = nil }
        if let subagents { feature.subagents = subagents }
        if var stepOverrides {
            stepOverrides.added = WorkflowStep.normalise(stepOverrides.added)
            feature.stepOverrides = stepOverrides.isEmpty ? nil : stepOverrides
        }
        if clearBranch { feature.branch = nil }
        if let branch { feature.branch = branch }
        if clearPR {
            feature.prUrl = nil
            feature.prState = nil
            feature.prChecks = nil
            feature.prReviewDecision = nil
            feature.prConflicting = nil
        }
        if let prUrl {
            // A different PR: what was learnt about the old one no longer applies.
            if prUrl != feature.prUrl {
                feature.prState = nil
                feature.prChecks = nil
                feature.prReviewDecision = nil
                feature.prConflicting = nil
            }
            feature.prUrl = prUrl
        }
        if let prState { feature.prState = prState }
        if let prSignals {
            feature.prChecks = prSignals.checks
            feature.prReviewDecision = prSignals.reviewDecision
            feature.prConflicting = prSignals.conflicting
        }
    }
}

public enum StoreError: Error, Sendable, Equatable, LocalizedError {
    case noSuchProject(Int64)
    case noSuchFeature(Int64)
    case duplicateProject(String)
    /// `updateFeature(onlyIf:)` found the feature changed since it was read.
    case precondition(Int64)
    case noSuchQuestion(Int64)
    case alreadyAnswered(Int64)
    /// A feature can't block itself.
    case selfDependency(Int64)
    /// The blocker already waits, directly or not, on the feature.
    case dependencyCycle(featureId: Int64, blockedBy: Int64)

    public var errorDescription: String? {
        switch self {
        case .noSuchProject(let id): "No project with id \(id)."
        case .noSuchFeature(let id): "No feature with id \(id)."
        case .duplicateProject(let path): "A project for \(path) already exists."
        case .precondition(let id): "Feature \(id) changed since it was read; nothing was written."
        case .noSuchQuestion(let id): "No question note with id \(id)."
        case .alreadyAnswered(let id): "Question \(id) has already been answered."
        case .selfDependency(let id): "Feature \(id) can't block itself."
        case .dependencyCycle(let id, let blocker):
            "#\(blocker) already waits on #\(id), directly or through other features: blocking #\(id) on it would make a loop."
        }
    }
}
