import Foundation

struct ExecResult: Sendable {
    var stdout: String
    var stderr: String
    var status: Int32
}

enum DesktopError: Error, LocalizedError {
    case binaryNotFound
    case spawnFailed(String)
    case timedOut(String)
    case exited(Int32, String)

    var errorDescription: String? { description }

    var description: String {
        switch self {
        case .binaryNotFound:
            return "agent-desktop binary not found on PATH (install: brew install agent-desktop)"
        case .spawnFailed(let detail):
            return "failed to launch agent-desktop: \(detail)"
        case .timedOut(let command):
            return "agent-desktop \(command) timed out"
        case .exited(let code, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "agent-desktop exited \(code)" + (trimmed.isEmpty ? "" : ": \(trimmed)")
        }
    }
}

/// Thin async wrapper around the `agent-desktop` CLI.
///
/// Every call is headless by default: no `--headed`, no focus theft, no cursor
/// movement. Calls are namespaced under the `appledive` session so refs stay
/// consistent across tool calls.
enum Desktop {

    static let session = "appledive"

    private static let binary: String? = resolveBinary()

    private static func resolveBinary() -> String? {
        let fm = FileManager.default
        var candidates = [
            "/opt/homebrew/bin/agent-desktop",
            "/usr/local/bin/agent-desktop",
            NSHomeDirectory() + "/.local/bin/agent-desktop",
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append(String(dir) + "/agent-desktop")
            }
        }
        for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    /// Run `agent-desktop` with arguments. Throws on spawn failure, timeout,
    /// or non-zero exit unless `allowFailure` is set.
    @discardableResult
    static func run(
        _ arguments: [String],
        timeout: TimeInterval = 30,
        allowFailure: Bool = false
    ) async throws -> ExecResult {
        guard let path = binary else { throw DesktopError.binaryNotFound }

        // Namespace every call so snapshot refs resolve consistently.
        var args = arguments
        if !args.contains("--session") {
            args += ["--session", session]
        }
        return try await spawn(executable: path, arguments: args, timeout: timeout, allowFailure: allowFailure)
    }

    /// Run an arbitrary system binary (e.g. `/usr/bin/open`) — no agent-desktop
    /// binary and no `--session` args. The first element is the executable.
    @discardableResult
    static func system(
        _ arguments: [String],
        timeout: TimeInterval = 15
    ) async throws -> ExecResult {
        guard let exe = arguments.first, !exe.isEmpty else {
            throw DesktopError.spawnFailed("empty command")
        }
        return try await spawn(
            executable: exe, arguments: Array(arguments.dropFirst()),
            timeout: timeout, allowFailure: false
        )
    }

    private static func spawn(
        executable path: String,
        arguments args: [String],
        timeout: TimeInterval,
        allowFailure: Bool
    ) async throws -> ExecResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args

        // Accumulate output via readabilityHandler and learn about exit via
        // terminationHandler — never block on pipe EOF or waitUntilExit. A
        // descendant inheriting the pipes, or a termination that races the
        // poll loop, must not be able to hang a tool call forever.
        final class Sink: @unchecked Sendable {
            private var _out = Data()
            private var _err = Data()
            private let lock = NSLock()
            func add(_ data: Data, error: Bool) {
                lock.lock()
                defer { lock.unlock() }
                if error { _err.append(data) } else { _out.append(data) }
            }
            var stdout: String {
                lock.lock()
                defer { lock.unlock() }
                return String(data: _out, encoding: .utf8) ?? ""
            }
            var stderr: String {
                lock.lock()
                defer { lock.unlock() }
                return String(data: _err, encoding: .utf8) ?? ""
            }
        }
        let sink = Sink()

        let outPipe = Pipe()
        let errPipe = Pipe()
        for (pipe, isErr) in [(outPipe, false), (errPipe, true)] {
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                } else {
                    sink.add(chunk, error: isErr)
                }
            }
        }
        process.standardOutput = outPipe
        process.standardError = errPipe

        final class ExitFlag: @unchecked Sendable {
            private var _exited = false
            private let lock = NSLock()
            func signal() {
                lock.lock()
                _exited = true
                lock.unlock()
            }
            var hasExited: Bool {
                lock.lock()
                defer { lock.unlock() }
                return _exited
            }
        }
        let exited = ExitFlag()
        process.terminationHandler = { _ in exited.signal() }

        do {
            try process.run()
        } catch {
            throw DesktopError.spawnFailed(error.localizedDescription)
        }

        let deadline = Date().addingTimeInterval(timeout)
        while !exited.hasExited {
            if Date() > deadline {
                process.terminate()
                // Brief grace, then SIGKILL. The pipes may stay open if a
                // descendant inherited them, so don't wait for EOF here.
                let killDeadline = Date().addingTimeInterval(2)
                while process.isRunning, Date() < killDeadline {
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
                throw DesktopError.timedOut(args.joined(separator: " "))
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        // Let readabilityHandlers flush data already in the pipe buffers.
        try await Task.sleep(nanoseconds: 100_000_000)

        let result = ExecResult(
            stdout: sink.stdout,
            stderr: sink.stderr,
            status: process.terminationStatus
        )
        if result.status != 0 && !allowFailure {
            throw DesktopError.exited(result.status, result.stderr)
        }
        return result
    }

    /// Run a command and decode the `{version, ok, command, data}` envelope.
    /// Tolerates stray non-JSON noise before the payload.
    static func json(_ arguments: [String], timeout: TimeInterval = 30) async throws -> [String: Any] {
        let result = try await run(arguments, timeout: timeout)
        guard let start = result.stdout.firstIndex(of: "{") else {
            throw DesktopError.exited(result.status, "unparseable output: \(result.stdout.prefix(400))")
        }
        let payload = String(result.stdout[start...])
        guard let obj = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
            throw DesktopError.exited(result.status, "non-object JSON: \(payload.prefix(400))")
        }
        if let ok = obj["ok"] as? Bool, !ok {
            let message = (obj["error"] as? [String: Any])?["message"] as? String
                ?? (obj["data"] as? String)
                ?? payload
            throw DesktopError.exited(result.status, message)
        }
        return obj
    }

    /// The `data` field of an agent-desktop JSON response.
    static func data(_ arguments: [String], timeout: TimeInterval = 30) async throws -> Any? {
        try await json(arguments, timeout: timeout)["data"]
    }
}
