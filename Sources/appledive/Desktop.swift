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

        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw DesktopError.spawnFailed(error.localizedDescription)
        }

        // Drain pipes concurrently so a chatty child can't deadlock on a full buffer.
        async let stdoutTask = Task.detached(priority: .userInitiated) {
            String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        }.value
        async let stderrTask = Task.detached(priority: .userInitiated) {
            String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        }.value

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if Date() > deadline {
                process.terminate()
                _ = await stdoutTask
                _ = await stderrTask
                throw DesktopError.timedOut(args.joined(separator: " "))
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        process.waitUntilExit()

        let result = ExecResult(
            stdout: await stdoutTask,
            stderr: await stderrTask,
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
