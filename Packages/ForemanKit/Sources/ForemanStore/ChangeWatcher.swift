import Foundation
import GRDB

/// Notices commits to the database from any connection, including other processes.
///
/// It polls `PRAGMA data_version` on its own connection. SQLite changes that value whenever a connection other
/// than the one asking commits, so the app's own writes (made through `FeatureStore.dbPool`) count too.
/// GRDB's `ValueObservation` can't do this: it only sees writes made through the same database pool.
public final class ChangeWatcher: Sendable {
    private let queue: DatabaseQueue

    public init(path: String) throws {
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(2)
        queue = try DatabaseQueue(path: path, configuration: config)
    }

    public convenience init(store: FeatureStore) throws {
        try self.init(path: store.path)
    }

    /// The current `data_version` of this watcher's connection.
    public func dataVersion() throws -> Int64 {
        try queue.read { db in try Int64.fetchOne(db, sql: "PRAGMA data_version") ?? 0 }
    }

    /// Yields once per poll in which the database changed. Cancel the iterating task to stop.
    public func changes(every interval: Duration = .seconds(1)) -> AsyncStream<Void> {
        AsyncStream { continuation in
            let task = Task {
                var last = (try? self.dataVersion()) ?? 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    guard let now = try? self.dataVersion() else { continue }
                    if now != last {
                        last = now
                        continuation.yield()
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
