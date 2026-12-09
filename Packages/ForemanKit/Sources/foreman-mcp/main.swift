import Foundation
import ForemanMCPCore
import ForemanStore
import MCP
import Synchronization

// foreman-mcp            stdio MCP server for the `foreman` Claude Code plugin.
// foreman-mcp context    prints the briefing for $FOREMAN_FEATURE_ID (nothing without it); the SessionStart hook
//                        runs `context --hook`, which wraps it as the hook's JSON output.

let version = "0.2.0"
let env = ProcessInfo.processInfo.environment
let arguments = Array(CommandLine.arguments.dropFirst())

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("foreman-mcp: \(message)\n".utf8))
    exit(1)
}

func makeSession() throws -> ForemanSession {
    let store = try FeatureStore(path: DatabaseLocation.path(environment: env))
    return ForemanSession(store: store, environment: env, cwd: FileManager.default.currentDirectoryPath)
}

switch arguments.first {
case "context":
    let hook = arguments.dropFirst().contains("--hook")
    let featureId = env[ForemanSession.featureIdKey]?.trimmingCharacters(in: .whitespaces) ?? ""
    // An ordinary session: say nothing, and don't create a database just to look.
    if featureId.isEmpty { exit(0) }
    do {
        guard let markdown = try makeSession().contextMarkdown() else { exit(0) }
        print(hook ? try ForemanSession.sessionStartHookJSON(markdown) : markdown, terminator: hook ? "\n" : "")
        exit(0)
    } catch {
        fail("context: \(error.localizedDescription)")
    }
case "--version", "version":
    print(version)
    exit(0)
case "--help", "-h", "help":
    print("""
        usage: foreman-mcp                 run the stdio MCP server
               foreman-mcp context [--hook] print the briefing for $FOREMAN_FEATURE_ID

        Database: $FOREMAN_DB, or ~/Library/Application Support/Foreman/foreman.db
        """)
    exit(0)
case nil:
    break
case let other?:
    fail("unknown command \"\(other)\" (try --help)")
}

// MARK: - MCP server

func toValue(_ json: JSONValue) -> Value {
    guard let data = try? JSONEncoder().encode(json), let value = try? JSONDecoder().decode(Value.self, from: data) else {
        return .null
    }
    return value
}

func toJSON(_ arguments: [String: Value]?) -> [String: JSONValue] {
    guard let arguments, let data = try? JSONEncoder().encode(arguments),
        let json = try? JSONDecoder().decode([String: JSONValue].self, from: data)
    else { return [:] }
    return json
}

/// Opens the store on first use and retries on the next call if that failed (a bad $FOREMAN_DB, or losing a
/// migration race with the app), so the server starts anyway and the failure reaches Claude as a tool error.
final class SessionBox: Sendable {
    private let session = Mutex<ForemanSession?>(nil)
    func get() throws -> ForemanSession {
        try session.withLock { cached in
            if let cached { return cached }
            let made = try makeSession()
            cached = made
            return made
        }
    }
}
let session = SessionBox()

let server = Server(
    name: "foreman",
    version: version,
    instructions: """
        Foreman tracks feature work across repos. When $FOREMAN_FEATURE_ID is set this session was started on that \
        feature: tools default `id` to it. Status lifecycle: idea → ready → in_progress → review (PR open) → done \
        (merged). Log milestones with add_note, file out-of-scope work with create_feature.
        """,
    capabilities: .init(tools: .init(listChanged: false)))

await server.withMethodHandler(ListTools.self) { _ in
    .init(tools: ForemanSession.toolSpecs.map {
        Tool(name: $0.name, description: $0.description, inputSchema: toValue($0.schema))
    })
}

await server.withMethodHandler(CallTool.self) { params in
    do {
        let text = try session.get().call(name: params.name, arguments: toJSON(params.arguments))
        return .init(content: [.text(text: text, annotations: nil, _meta: nil)], isError: false)
    } catch {
        let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        return .init(content: [.text(text: message, annotations: nil, _meta: nil)], isError: true)
    }
}

do {
    try await server.start(transport: StdioTransport())
    await server.waitUntilCompleted()
} catch {
    fail("server: \(error.localizedDescription)")
}
