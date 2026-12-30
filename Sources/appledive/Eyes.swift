import Foundation

/// On-device vision via Apple's `fm` CLI (Foundation Models framework).
///
/// v0 shells out to `/usr/bin/fm` because the CLT SDK (26.5) predates the
/// image-prompt API that ships in the macOS 27 SDK. When the toolchain catches
/// up this becomes a direct `LanguageModelSession` call behind the same
/// interface — no tool changes needed.
///
/// Requires `sudo fm license` once per machine and Apple Intelligence enabled.
enum Eyes {

    enum EyesError: Error, LocalizedError {
        case unavailable(String)
        case failed(String)
        case badResponse(String)

        var errorDescription: String? { description }

        var description: String {
            switch self {
            case .unavailable(let why): return "on-device model unavailable: \(why)"
            case .failed(let why): return "fm failed: \(why)"
            case .badResponse(let why): return "could not parse model response: \(why)"
            }
        }
    }

    /// Cached availability probe. `fm` prints a license nag and exits non-zero
    /// until `sudo fm license` has been accepted.
    private actor ProbeCache {
        var result: Result<Bool, EyesError>?

        func set(_ value: Result<Bool, EyesError>) { result = value }
    }
    private static let cache = ProbeCache()

    static func isAvailable() async -> Bool {
        if let cached = await cache.result { return (try? cached.get()) ?? false }
        let result = await probe()
        await cache.set(result)
        return (try? result.get()) ?? false
    }

    static func unavailableReason() async -> String {
        switch await probe() {
        case .success: return "available"
        case .failure(let error): return error.description
        }
    }

    private static func probe() async -> Result<Bool, EyesError> {
        if let cached = await cache.result { return cached }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/fm")
        process.arguments = ["--version"]
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = Pipe()
        do {
            try process.run()
        } catch {
            return .failure(.unavailable("/usr/bin/fm not found (needs macOS 27+)"))
        }
        let stderr = await Task.detached {
            String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        }.value
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        let combined = stderr.lowercased()
        if combined.contains("legal notice") || combined.contains("license") {
            return .failure(.unavailable("run `sudo fm license` to accept the Foundation Models terms"))
        }
        return .success(process.terminationStatus == 0)
    }

    /// Ask the on-device model a question, optionally about an image.
    static func ask(_ prompt: String, imagePath: String?, timeout: TimeInterval = 120) async throws -> String {
        guard await isAvailable() else {
            throw EyesError.unavailable(await unavailableReason())
        }
        var arguments = ["respond", prompt]
        if let imagePath { arguments += ["--image", imagePath] }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/fm")
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            throw EyesError.failed(error.localizedDescription)
        }
        async let stdoutTask = Task.detached {
            String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        }.value
        async let stderrTask = Task.detached {
            String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        }.value
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if Date() > deadline {
                process.terminate()
                throw EyesError.failed("timed out after \(Int(timeout))s")
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        process.waitUntilExit()
        let stdout = await stdoutTask
        let stderr = await stderrTask
        guard process.terminationStatus == 0 else {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.lowercased().contains("legal notice") || detail.lowercased().contains("license") {
                throw EyesError.unavailable("run `sudo fm license` to accept the Foundation Models terms")
            }
            throw EyesError.failed(detail.isEmpty ? "exit \(process.terminationStatus)" : detail)
        }
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Ground a natural-language target to pixel coordinates in `imagePath`.
    /// Returns nil when the model reports the target isn't visible.
    static func ground(_ target: String, in imagePath: String) async throws -> (x: Int, y: Int, confidence: Double)? {
        let prompt = """
        You are a UI grounding model. In the provided screenshot, locate the UI element described as: "\(target)"
        Reply with ONLY a JSON object, no prose: {"x": <integer pixel x>, "y": <integer pixel y>, "confidence": <0.0-1.0>}
        If the element is not visible or ambiguous, reply: {"x": null, "y": null, "confidence": 0.0}
        """
        let raw = try await ask(prompt, imagePath: imagePath)
        return parseGrounding(raw)
    }

    /// Lenient JSON extraction — models wrap output in prose or code fences.
    static func parseGrounding(_ raw: String) -> (x: Int, y: Int, confidence: Double)? {
        guard let start = raw.firstIndex(of: "{"),
              let end = raw.lastIndex(of: "}") else { return nil }
        let jsonText = String(raw[start...end])
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard let x = obj["x"] as? Int, let y = obj["y"] as? Int else { return nil }
        let confidence = obj["confidence"] as? Double ?? 0.5
        guard confidence > 0 else { return nil }
        return (x, y, confidence)
    }
}
