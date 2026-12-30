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
        case .success(true): return "available"
        case .success(false): return "fm probe failed (exit non-zero)"
        case .failure(let error): return error.description
        }
    }

    private static func probe() async -> Result<Bool, EyesError> {
        if let cached = await cache.result { return cached }
        // `fm models` is the definitive probe: exits non-zero with the license
        // nag until `sudo fm license` is accepted, and lists the on-device
        // model once it is.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/fm")
        process.arguments = ["models"]
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            return .failure(.unavailable("/usr/bin/fm not found (needs macOS 27+)"))
        }
        async let outTask = Task.detached {
            String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }.value
        async let errTask = Task.detached {
            String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }.value
        let deadline = Date().addingTimeInterval(8)
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        let combined = ((await outTask) + (await errTask)).lowercased()
        if combined.contains("legal notice") || combined.contains("you must agree") {
            return .failure(.unavailable("run `sudo fm license` to accept the Foundation Models terms"))
        }
        // `fm models` exits 1 even on success — the model list is the signal.
        return .success(combined.contains("system"))
    }

    /// Ask the on-device model a question, optionally about an image.
    /// `extraArgs` are appended verbatim (e.g. --schema, --tool, --use-case).
    /// Plain prompts route through the persistent `fm serve` endpoint when
    /// it's up (~0.5s warm vs ~0.9s+ spawn); structured/tool calls spawn.
    static func ask(
        _ prompt: String,
        imagePath: String?,
        extraArgs: [String] = [],
        timeout: TimeInterval = 120
    ) async throws -> String {
        guard await isAvailable() else {
            throw EyesError.unavailable(await unavailableReason())
        }
        if extraArgs.isEmpty,
           let viaServe = try? await Serve.shared.chat(prompt, imagePath: imagePath, timeout: timeout) {
            return viaServe
        }
        var arguments = ["respond", prompt]
        if let imagePath { arguments += ["--image", imagePath] }
        arguments += extraArgs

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
            String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }.value
        async let stderrTask = Task.detached {
            String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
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

    /// Display name of the on-device model, e.g. "AFM 3 Core Advanced".
    static func modelName() async -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/fm")
        process.arguments = ["models"]
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = Pipe()
        guard let _ = try? process.run() else { return "unknown" }
        let output = await Task.detached {
            String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }.value
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        // Line like: "  ✓ system (AFM 3 Core Advanced)"
        for line in output.split(separator: "\n") {
            if line.contains("system") {
                if let open = line.firstIndex(of: "("), let close = line.firstIndex(of: ")") {
                    return String(line[line.index(after: open)..<close])
                }
                return "system"
            }
        }
        return "system"
    }

    /// Persistent `fm serve` endpoint — OpenAI Chat Completions over loopback
    /// TCP. Spawns lazily on first use, keeps the model warm, and falls back
    /// to per-call `fm respond` when it can't start (port taken, etc.).
    private actor Serve {
        static let shared = Serve()

        private var process: Process?
        private var port: Int?
        private var probed = false

        private static let candidatePorts = [19776, 19777, 19778, 19779, 19780]

        /// Ensure the server is running; returns false when unavailable.
        private func ensure() async -> Bool {
            if probed { return port != nil }
            probed = true
            for p in Self.candidatePorts {
                if await spawn(port: p) {
                    port = p
                    return true
                }
            }
            return false
        }

        private func spawn(port p: Int) async -> Bool {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/fm")
            proc.arguments = ["serve", "--host", "127.0.0.1", "--port", String(p)]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            guard let _ = try? proc.run() else { return false }
            // Health-check until ready or the process dies.
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if !proc.isRunning { return false }
                if await healthy(port: p) {
                    process = proc
                    return true
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            proc.terminate()
            return false
        }

        private func healthy(port p: Int) async -> Bool {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(p)/health")!)
            req.timeoutInterval = 1
            guard let (_, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
            return true
        }

        /// One chat completion. Returns nil on any failure (caller falls back).
        func chat(_ prompt: String, imagePath: String?, timeout: TimeInterval) async throws -> String? {
            guard await ensure(), let port else { return nil }

            var parts: [[String: Any]] = [["type": "text", "text": prompt]]
            if let imagePath,
               let data = try? Data(contentsOf: URL(fileURLWithPath: imagePath)) {
                parts.append([
                    "type": "image_url",
                    "image_url": ["url": "data:image/png;base64,\(data.base64EncodedString())"],
                ])
            }
            let body: [String: Any] = [
                "model": "system",
                "messages": [["role": "user", "content": parts]],
                "stream": false,
            ]
            guard let payload = try? JSONSerialization.data(withJSONObject: body),
                  var req = Optional(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)) else {
                return nil
            }
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = payload
            req.timeoutInterval = timeout

            let (data, resp): (Data, URLResponse)
            do {
                (data, resp) = try await URLSession.shared.data(for: req)
            } catch {
                return nil
            }
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any],
                  let content = message["content"] as? String else {
                return nil
            }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        func shutdown() {
            process?.terminate()
            process = nil
            port = nil
            probed = false
        }
    }

    /// Terminate the fm serve child on server shutdown.
    static func shutdown() async {
        await Serve.shared.shutdown()
    }

    /// Structured grounding result from `fm --schema`.
    struct GroundHit: Sendable {
        var found: Bool
        var x: Int
        var y: Int
        var confidence: Double
        var label: String
    }

    /// fm structured-output schema for grounding (generated shape verified
    /// against `fm schema object`; inline JSON is accepted by --schema).
    private static let groundingSchema = """
    {"type":"object","title":"Grounding","additionalProperties":false,\
    "properties":{"found":{"type":"boolean"},"x":{"type":"integer"},\
    "y":{"type":"integer"},"confidence":{"type":"number"},\
    "label":{"type":"string"}},\
    "required":["found","x","y","confidence","label"],\
    "x-order":["found","x","y","confidence","label"]}
    """

    /// Ground a natural-language target to pixel coordinates in `imagePath`.
    /// Returns nil when the model reports the target isn't visible.
    static func ground(_ target: String, in imagePath: String) async throws -> GroundHit? {
        let prompt = """
        Locate the UI element described as: "\(target)"
        x and y are the pixel coordinates of the element's center in the image.
        Set found=false with x=0, y=0, confidence=0 when the element is not visible.
        """
        let raw = try await ask(prompt, imagePath: imagePath, extraArgs: [
            "--schema", groundingSchema, "--no-stream", "--greedy",
        ])
        return parseGrounding(raw)
    }

    /// Parse the structured `fm --schema` response.
    static func parseGrounding(_ raw: String) -> GroundHit? {
        guard let start = raw.firstIndex(of: "{"),
              let end = raw.lastIndex(of: "}") else { return nil }
        let jsonText = String(raw[start...end])
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let found = obj["found"] as? Bool ?? false
        let x = obj["x"] as? Int ?? 0
        let y = obj["y"] as? Int ?? 0
        let confidence = obj["confidence"] as? Double ?? 0
        let label = obj["label"] as? String ?? ""
        guard found, x > 0, y > 0, confidence > 0 else { return nil }
        return GroundHit(found: true, x: x, y: y, confidence: confidence, label: label)
    }
}
