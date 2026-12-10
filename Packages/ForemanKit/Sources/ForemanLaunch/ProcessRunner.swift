import Foundation

/// A process that ran past its timeout and was terminated.
public struct ProcessTimedOut: Error, Sendable, Equatable, LocalizedError {
    /// The executable and its arguments, for the message.
    public var command: String
    public var timeout: Duration

    public init(command: String, timeout: Duration) {
        self.command = command
        self.timeout = timeout
    }

    public var errorDescription: String? {
        "\(command) didn't finish within \(timeout.components.seconds) s and was stopped."
    }
}

/// Runs a process off the calling actor and collects what it printed, with an optional timeout.
public enum ProcessRunner {
    /// Runs `executable` with `arguments` and `stdin` (empty if nil) and returns its exit status and output. It gets
    /// `environment` if given, else this process's.
    ///
    /// Pass non-ASCII text on stdin rather than as an argument: `Process` converts arguments to their file-system
    /// representation, which decomposes them (NFD).
    ///
    /// Never blocks the caller's thread: the process is awaited and its pipes are drained on background threads.
    /// After `timeout`, the process gets SIGTERM (SIGKILL two seconds later if it's still there) and this throws
    /// `ProcessTimedOut` straight away, without waiting for the pipes. Cancelling the calling task terminates the
    /// process too, and throws `CancellationError`.
    public static func run(
        executable: URL, arguments: [String], stdin: Data? = nil, environment: [String: String]? = nil,
        timeout: Duration?
    ) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        let input = stdin.map { _ in Pipe() }
        if let input {
            // A process that exits without reading makes the write fail with EPIPE instead of killing us with SIGPIPE.
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            process.standardInput = input
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let box = Box()
        let command = ([executable.lastPathComponent] + arguments.prefix(1)).joined(separator: " ")

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ProcessOutput, any Error>) in
                box.setContinuation(continuation)
                guard box.isPending else { return }  // Cancelled before it started.
                let group = DispatchGroup()
                group.enter()
                process.terminationHandler = { _ in group.leave() }
                do {
                    try process.run()
                } catch {
                    box.finish(.failure(error))
                    return
                }
                box.setProcess(process)
                if let input, let stdin {
                    DispatchQueue.global(qos: .utility).async {
                        try? input.fileHandleForWriting.write(contentsOf: stdin)
                        try? input.fileHandleForWriting.close()
                    }
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    box.stdout = out.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    box.stderr = err.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.notify(queue: .global(qos: .utility)) {
                    box.finish(
                        .success(
                            ProcessOutput(
                                status: process.terminationStatus,
                                stdout: String(decoding: box.stdout, as: UTF8.self),
                                stderr: String(decoding: box.stderr, as: UTF8.self))))
                }
                if let timeout {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout.timeInterval) {
                        guard box.isPending else { return }
                        // Resolve before signalling: once terminated, the process can exit and its normal
                        // completion would otherwise win the race and report status 15 instead of the timeout.
                        box.finish(.failure(ProcessTimedOut(command: command, timeout: timeout)))
                        box.stop()
                    }
                }
            }
        } onCancel: {
            box.finish(.failure(CancellationError()))
            box.stop()
        }
    }

    /// The continuation (resumed once), the process (to stop it) and the collected output, behind a lock.
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<ProcessOutput, any Error>?
        private var process: Process?
        private var cancelled = false
        private var done = false
        private var _stdout = Data()
        private var _stderr = Data()

        var stdout: Data {
            get { lock.withLock { _stdout } }
            set { lock.withLock { _stdout = newValue } }
        }
        var stderr: Data {
            get { lock.withLock { _stderr } }
            set { lock.withLock { _stderr = newValue } }
        }
        var isPending: Bool { lock.withLock { !done } }

        func setContinuation(_ continuation: CheckedContinuation<ProcessOutput, any Error>) {
            let alreadyCancelled = lock.withLock {
                self.continuation = continuation
                return cancelled
            }
            if alreadyCancelled { finish(.failure(CancellationError())) }
        }

        func setProcess(_ process: Process) {
            let stopNow = lock.withLock {
                self.process = process
                return cancelled
            }
            if stopNow { stop() }
        }

        /// SIGTERM now, SIGKILL in two seconds if it's still running.
        func stop() {
            let process = lock.withLock {
                cancelled = true
                return self.process
            }
            guard let process, process.isRunning else { return }
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }

        func finish(_ result: Result<ProcessOutput, any Error>) {
            let continuation: CheckedContinuation<ProcessOutput, any Error>? = lock.withLock {
                guard !done, let continuation = self.continuation else { return nil }
                done = true
                self.continuation = nil
                return continuation
            }
            continuation?.resume(with: result)
        }
    }
}

extension Duration {
    /// Seconds as a `TimeInterval`.
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
