#if DEBUG
    import ForemanStore
    import Foundation

    /// Fills an empty database with demo projects, features, runs and notes (`-ForemanSeedDemo YES`).
    /// The repo paths are made-up folders under the database's directory; nothing is cloned or run.
    enum DemoSeeder {
        static func seedIfEmpty(_ store: FeatureStore) throws {
            guard try store.projects().isEmpty else { return }
            let root = (store.path as NSString).deletingLastPathComponent + "/demo-repos"

            let whittle = try store.addProject(Project(
                name: "Whittle", repoPath: root + "/Whittle",
                workflowSteps: [
                    WorkflowStep(command: "/code-review", args: "high"), WorkflowStep(command: "/simplify"),
                    WorkflowStep(command: "/verify", stage: .afterFeedback),
                ], enforceSteps: true)
            ).id!
            let foreman = try store.addProject(
                Project(name: "Foreman", repoPath: root + "/Foreman", doneKind: .commit, maxParallel: 2)
            ).id!
            let site = try store.addProject(
                Project(name: "homelab-site", repoPath: root + "/homelab-site", useWorktree: false, doneKind: .manual)
            ).id!

            let vcarve = try store.createFeature(
                projectId: whittle, title: "V-carve flat-bottom clearing", body: """
                    Clear the flat area of a V-carve with a **flat end mill** before the V bit finishes the walls.

                    - Reuse the pocket generator for the clearing pass
                    - The V bit only cuts the sloped walls

                    See `VCarveGenerator` for the current single-tool path.
                    """,
                acceptance: "- Golden G-code for the two-tool case\n- Simulation shows no gouges",
                status: .ready, priority: 2)
            try store.updateFeature(id: vcarve.id!, FeatureChange(status: .inProgress), author: "foreman")
            try store.addRun(Run(
                featureId: vcarve.id!, sessionId: UUID().uuidString.lowercased(), worktreeName: vcarve.worktreeName,
                workingDirectory: root + "/Whittle", ghosttyTerminalId: "demo-1", startedAt: Date().addingTimeInterval(-1800),
                usage: RunUsage(
                    inputTokens: 5_200, outputTokens: 48_000, cacheReadTokens: 2_900_000, cacheWriteTokens: 240_000,
                    costUSD: 1.89, responses: 62, models: ["claude-sonnet-5-5"], duration: 1_740)))
            try store.addNote(featureId: vcarve.id!, author: "claude:3f9a1c2e", kind: .progress,
                body: "Pocket clearing pass is wired in; writing the golden test next.")
            try store.addNote(featureId: vcarve.id!, author: "claude:3f9a1c2e", kind: .progress,
                body: "Step done: /code-review high")
            try store.addNote(featureId: vcarve.id!, author: "claude:3f9a1c2e", kind: .question,
                body: "Should the clearing tool step over 40% or follow the pocket operation's setting?")

            let tabs = try store.createFeature(
                projectId: whittle, title: "Holding tabs on profile cuts", body: "Add tabs to profile operations.",
                status: .inProgress, priority: 1)
            try store.addRun(Run(
                featureId: tabs.id!, sessionId: UUID().uuidString.lowercased(), worktreeName: tabs.worktreeName,
                workingDirectory: root + "/Whittle", startedAt: Date().addingTimeInterval(-7200)))

            // Whittle enforces its workflow steps: demo features skip them (enforceContract: false) to reach review.
            let dxf = try store.createFeature(
                projectId: whittle, title: "DXF spline import", status: .ready)
            try store.updateFeature(
                id: dxf.id!, FeatureChange(status: .review, branch: "feat-\(dxf.id!)-dxf-spline-import",
                    prUrl: "https://github.com/example/whittle/pull/61", prState: .open,
                    prSignals: PRSignals(checks: .failing, reviewDecision: .changesRequested)),
                author: "claude:a1b2c3d4", enforceContract: false)

            let nesting = try store.createFeature(
                projectId: whittle, title: "Nest parts on the sheet", status: .ready)
            try store.updateFeature(
                id: nesting.id!, FeatureChange(status: .review, branch: "feat-\(nesting.id!)-nest-parts-on-the-sheet",
                    prUrl: "https://github.com/example/whittle/pull/63", prState: .open,
                    prSignals: PRSignals(checks: .passing, conflicting: true)),
                author: "claude:5e6f7a8b", enforceContract: false)

            try store.createFeature(projectId: whittle, title: "Arc fitting in the post", status: .idea)
            try store.createFeature(projectId: whittle, title: "Tool library import from Vectric", status: .idea, priority: 1)

            let mcp = try store.createFeature(projectId: foreman, title: "MCP server: list_features tool", status: .ready, priority: 3)
            try store.updateFeature(id: mcp.id!, FeatureChange(status: .inProgress), author: "foreman")
            try store.addRun(Run(
                featureId: mcp.id!, sessionId: UUID().uuidString.lowercased(), worktreeName: mcp.worktreeName,
                workingDirectory: root + "/Foreman", startedAt: Date().addingTimeInterval(-600)))
            try store.addNote(featureId: mcp.id!, author: "claude:77e0aa10", kind: .progress, body: "Tool schema done.")
            let bulk = try store.createFeature(projectId: foreman, title: "Bulk Execute sheet", status: .ready)
            // A chain: the menu bar waits on the bulk sheet, which waits on the MCP tool.
            try store.addDependency(featureId: bulk.id!, blockedBy: mcp.id!, author: "user")
            try store.createFeature(
                projectId: foreman, title: "Menu bar summary", status: .ready, blockedBy: [bulk.id!])
            let shipped = try store.createFeature(projectId: foreman, title: "SQLite store", status: .review)
            try store.updateFeature(id: shipped.id!, FeatureChange(status: .done, branch: "feat-1-sqlite-store"), author: "user")

            try store.createFeature(projectId: site, title: "Dark mode", status: .idea)
            try store.createFeature(projectId: site, title: "Old landing page", status: .dropped)
        }
    }
#endif
