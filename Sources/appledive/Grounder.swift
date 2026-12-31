import Foundation

/// Local specialist GUI-grounding VLM: Liquid AI LFM3-VL-2B-ComputerUse.
///
/// Two backends, same OpenAI-compatible request shape:
///   - CoreAI `llm-server` (.aimodel bundle, int4 decoder+vision):
///     benchmarks/ground.py measured 25/30 hits at ~2s. Uses SSE streaming
///     with early-abort at the first coordinate match, and un-pads the
///     server-side 1024px `pad` image strategy back to image space.
///   - `llama-server` (GGUF + mmproj): 23/30 at ~3s. Non-streaming.
///
/// Enable the CoreAI backend with APPLEDIVE_GROUND_BACKEND=coreai (lazy
/// spawns llm-server from ~/Projects/coreai-models when the bundle is
/// present), or point APPLEDIVE_GROUND_URL at any running server — the
/// backend is auto-detected from /v1/models. APPLEDIVE_COREAI_SERVER and
/// APPLEDIVE_COREAI_BUNDLE override the binary/bundle paths.
///
/// Model files (download once):
///   ~/.local/share/appledive/models/LFM3-VL-2B-ComputerUse-Q4_K_M.gguf
///   ~/.local/share/appledive/models/mmproj-LFM3-VL-2B-ComputerUse-F16.gguf
/// from https://huggingface.co/Uddipan242/LFM3-VL-2B-ComputerUse (gguf/)
/// CoreAI bundles are exported by lfm3-vl-coreai/scripts/export.sh.
enum Grounder {

    struct Hit: Sendable {
        /// Pixel coordinates of the element center in the source image.
        var x: Double
        var y: Double
        var confidence: Double
        var label: String
    }

    // MARK: - server lifecycle

    private enum Backend: Sendable {
        case llamaCpp
        case coreai
    }

    private actor Server {
        static let shared = Server()

        private var process: Process?
        private var baseURL: String?
        private var backend: Backend = .llamaCpp
        private var modelName = "lfm3cu"
        private var probed = false

        private static let candidatePorts = [8766, 8767, 8768, 8769, 8770]
        private static let coreaiPorts = [8790, 8791, 8792, 8793, 8794]
        private static let modelDir = NSHomeDirectory()
            + "/.local/share/appledive/models"
        private static let modelGGUF = modelDir
            + "/LFM3-VL-2B-ComputerUse-Q4_K_M.gguf"
        private static let mmprojGGUF = modelDir
            + "/mmproj-LFM3-VL-2B-ComputerUse-F16.gguf"
        /// Preferred CoreAI bundle first (int4 decoder + int4 vision).
        static let coreaiBundleCandidates = [
            "lfm3-vlm-4bit-vq/lfm3_vl_2b_computeruse",
            "lfm3-vlm-4bit/lfm3_vl_2b_computeruse",
            "lfm3-vlm-ring/lfm3_vl_2b_computeruse",
            "lfm3-vlm-windowed/lfm3_vl_2b_computeruse",
        ].map { modelDir + "/" + $0 }
        private static let coreaiModelName = "lfm3_vl_coreai"

        /// Resolve the endpoint. APPLEDIVE_GROUND_URL wins and the backend
        /// is auto-detected from /v1/models; APPLEDIVE_GROUND_BACKEND=coreai
        /// forces the CoreAI spawn path; otherwise lazy-spawn llama-server
        /// when the binary and GGUFs are present.
        private func ensure() async -> String? {
            if probed { return baseURL }
            probed = true
            if let env = ProcessInfo.processInfo.environment["APPLEDIVE_GROUND_URL"],
               !env.isEmpty {
                if let probe = await probeModels(base: env) {
                    backend = probe.isCoreAI ? .coreai : .llamaCpp
                    baseURL = env
                    modelName = probe.modelName ?? modelName
                } else {
                    backend = .llamaCpp
                    baseURL = env
                }
                return baseURL
            }
            if ProcessInfo.processInfo.environment["APPLEDIVE_GROUND_BACKEND"] == "coreai" {
                return await ensureCoreAI()
            }
            guard FileManager.default.isExecutableFile(
                    atPath: "/opt/homebrew/bin/llama-server"),
                  FileManager.default.fileExists(atPath: Self.modelGGUF),
                  FileManager.default.fileExists(atPath: Self.mmprojGGUF)
            else { return nil }
            for p in Self.candidatePorts {
                // Adopt an already-running compatible server first — llama.cpp
                // children can outlive the appledive process that spawned them.
                if await servesLFM3(port: p) {
                    backend = .llamaCpp
                    baseURL = "http://127.0.0.1:\(p)"
                    return baseURL
                }
                if await spawn(port: p) {
                    backend = .llamaCpp
                    baseURL = "http://127.0.0.1:\(p)"
                    return baseURL
                }
            }
            return nil
        }

        /// CoreAI llm-server: adopt a running server on the candidate ports,
        /// else spawn one against the first available bundle.
        private func ensureCoreAI() async -> String? {
            guard let binary = Self.coreaiServerBinary(),
                  let bundle = Self.coreaiBundle()
            else { return nil }
            for p in Self.coreaiPorts {
                if await servesCoreAI(port: p) {
                    backend = .coreai
                    modelName = await probeModelName(port: p) ?? Self.coreaiModelName
                    baseURL = "http://127.0.0.1:\(p)"
                    return baseURL
                }
                if await spawnCoreAI(binary: binary, bundle: bundle, port: p) {
                    backend = .coreai
                    modelName = Self.coreaiModelName
                    baseURL = "http://127.0.0.1:\(p)"
                    return baseURL
                }
            }
            return nil
        }

        static func coreaiServerBinary() -> String? {
            if let env = ProcessInfo.processInfo.environment["APPLEDIVE_COREAI_SERVER"],
               !env.isEmpty, FileManager.default.isExecutableFile(atPath: env) {
                return env
            }
            let root = NSHomeDirectory() + "/Projects/coreai-models/.build/out/Products"
            for cfg in ["Release", "Debug"] {
                let path = "\(root)/\(cfg)/llm-server"
                if FileManager.default.isExecutableFile(atPath: path) { return path }
            }
            return nil
        }

        static func coreaiBundle() -> String? {
            if let env = ProcessInfo.processInfo.environment["APPLEDIVE_COREAI_BUNDLE"],
               !env.isEmpty,
               FileManager.default.fileExists(atPath: env + "/metadata.json") {
                return env
            }
            return coreaiBundleCandidates.first {
                FileManager.default.fileExists(atPath: $0 + "/metadata.json")
            }
        }

        /// True when the port serves a CoreAI vision model with lfm3 in its id.
        private func servesCoreAI(port p: Int) async -> Bool {
            guard let probe = await probeModels(base: "http://127.0.0.1:\(p)") else {
                return false
            }
            return probe.isCoreAI && probe.hasVision
                && (probe.modelName ?? "").localizedCaseInsensitiveContains("lfm3")
        }

        private func spawnCoreAI(binary: String, bundle: String, port p: Int) async -> Bool {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binary)
            proc.arguments = [
                "--model", bundle,
                "--port", String(p),
                "--server-model-name", Self.coreaiModelName,
            ]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            guard let _ = try? proc.run() else { return false }
            let deadline = Date().addingTimeInterval(60)
            while Date() < deadline {
                if !proc.isRunning { return false }
                if await healthy(port: p) {
                    process = proc
                    return true
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            proc.terminate()
            return false
        }

        /// /v1/models probe: CoreAI returns {"data":[{"id","capabilities"}]}
        /// with owned_by "coreai"; llama.cpp returns {"models":[{"name"}]}
        /// or an OpenAI-style list without capabilities.
        private struct ModelProbe {
            var isCoreAI = false
            var hasVision = false
            var modelName: String?
        }

        private func probeModels(base: String) async -> ModelProbe? {
            var req = URLRequest(url: URL(string: base + "/v1/models")!)
            req.timeoutInterval = 3
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            let entries = (obj["data"] as? [[String: Any]])
                ?? (obj["models"] as? [[String: Any]]) ?? []
            guard !entries.isEmpty else { return nil }
            var probe = ModelProbe()
            for e in entries {
                let id = (e["id"] as? String) ?? (e["name"] as? String) ?? ""
                let caps = e["capabilities"] as? [String] ?? []
                if (e["owned_by"] as? String) == "coreai" || e["capabilities"] != nil {
                    probe.isCoreAI = true
                    if caps.contains("vision") { probe.hasVision = true }
                }
                if probe.modelName == nil,
                   id.localizedCaseInsensitiveContains("lfm3") {
                    probe.modelName = id
                }
            }
            if probe.modelName == nil {
                probe.modelName = (entries.first?["id"] as? String)
                    ?? (entries.first?["name"] as? String)
            }
            return probe
        }

        private func probeModelName(port p: Int) async -> String? {
            await probeModels(base: "http://127.0.0.1:\(p)")?.modelName
        }

        /// True when the port serves an OpenAI endpoint whose model list
        /// mentions our GGUF (avoids adopting unrelated servers).
        private func servesLFM3(port p: Int) async -> Bool {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(p)/v1/models")!)
            req.timeoutInterval = 2
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = obj["models"] as? [[String: Any]] ?? obj["data"] as? [[String: Any]]
            else { return false }
            return models.contains {
                (($0["name"] as? String) ?? ($0["id"] as? String) ?? "")
                    .localizedCaseInsensitiveContains("lfm3")
            }
        }

        private func spawn(port p: Int) async -> Bool {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/llama-server")
            proc.arguments = [
                "-m", Self.modelGGUF,
                "--mmproj", Self.mmprojGGUF,
                "--port", String(p),
                "-c", "8192", "--jinja", "-ngl", "99",
            ]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            guard let _ = try? proc.run() else { return false }
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                if !proc.isRunning { return false }
                if await healthy(port: p) {
                    process = proc
                    return true
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            proc.terminate()
            return false
        }

        private func healthy(port p: Int) async -> Bool {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(p)/v1/models")!)
            req.timeoutInterval = 2
            guard let (_, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
            return true
        }

        /// One grounding request. Returns nil on any failure.
        func ground(
            _ target: String, imagePath: String,
            pixelWidth: Int, pixelHeight: Int,
            timeout: TimeInterval
        ) async -> Hit? {
            guard let base = await ensure(),
                  let imageData = try? Data(contentsOf: URL(fileURLWithPath: imagePath))
            else { return nil }

            let prompt = "Click the \(target)."
            if backend == .coreai {
                return await groundCoreAI(
                    base: base, target: target, prompt: prompt, imageData: imageData,
                    pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                    timeout: timeout
                )
            }

            let body: [String: Any] = [
                "model": modelName,
                "messages": [["role": "user", "content": [
                    ["type": "text", "text": prompt],
                    ["type": "image_url", "image_url": [
                        "url": "data:image/png;base64,\(imageData.base64EncodedString())",
                    ]],
                ]]],
                "max_tokens": 1200,
                "temperature": 0,
            ]
            guard let payload = try? JSONSerialization.data(withJSONObject: body),
                  var req = Optional(URLRequest(
                      url: URL(string: base + "/v1/chat/completions")!))
            else { return nil }
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = payload
            req.timeoutInterval = timeout

            let (data, resp): (Data, URLResponse)
            do {
                (data, resp) = try await URLSession.shared.data(for: req)
            } catch { return nil }
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any]
            else { return nil }

            let content = message["content"] as? String ?? ""
            let reasoning = message["reasoning_content"] as? String ?? ""
            guard let norm = parseCoords(content: content, reasoning: reasoning,
                                         pixelWidth: pixelWidth,
                                         pixelHeight: pixelHeight)
            else { return nil }
            return Hit(
                x: norm.x / 1000.0 * Double(pixelWidth),
                y: norm.y / 1000.0 * Double(pixelHeight),
                confidence: 0.7, label: target
            )
        }

        /// CoreAI path: stream the completion and stop at the first
        /// coordinate match — the model deliberates in reasoning_content
        /// before answering, so early-abort saves most of the decode tail.
        /// Coordinates come back 0-1000 over the server's padded 1024px
        /// canvas and are un-padded to the sent image's pixel space.
        private func groundCoreAI(
            base: String, target: String, prompt: String, imageData: Data,
            pixelWidth: Int, pixelHeight: Int,
            timeout: TimeInterval
        ) async -> Hit? {
            let body: [String: Any] = [
                "model": modelName,
                "messages": [["role": "user", "content": [
                    ["type": "text", "text": prompt],
                    ["type": "image_url", "image_url": [
                        "url": "data:image/png;base64,\(imageData.base64EncodedString())",
                    ]],
                ]]],
                "max_tokens": 1200,
                "temperature": 0,
                "stream": true,
            ]
            guard let payload = try? JSONSerialization.data(withJSONObject: body),
                  var req = Optional(URLRequest(
                      url: URL(string: base + "/v1/chat/completions")!))
            else { return nil }
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.httpBody = payload
            req.timeoutInterval = timeout

            let bytes: URLSession.AsyncBytes
            let resp: URLResponse
            do {
                (bytes, resp) = try await URLSession.shared.bytes(for: req)
            } catch { return nil }
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }

            var content = ""
            var reasoning = ""
            do {
                for try await line in bytes.lines {
                    guard line.hasPrefix("data:") else { continue }
                    let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if payload == "[DONE]" { break }
                    guard let chunk = try? JSONSerialization.jsonObject(
                            with: Data(payload.utf8)) as? [String: Any],
                        let choices = chunk["choices"] as? [[String: Any]],
                        let delta = choices.first?["delta"] as? [String: Any]
                    else { continue }
                    if let c = delta["content"] as? String { content += c }
                    if let r = delta["reasoning_content"] as? String { reasoning += r }
                    if let norm = parseCoords(
                        content: content, reasoning: reasoning,
                        pixelWidth: pixelWidth, pixelHeight: pixelHeight
                    ), let point = Self.unpadCanvas(
                        norm.x, norm.y,
                        pixelWidth: pixelWidth, pixelHeight: pixelHeight
                    ) {
                        return Hit(
                            x: point.0, y: point.1,
                            confidence: 0.7, label: target
                        )
                    }
                }
            } catch { /* stream ended or cancelled */ }

            // Stream exhausted without a match: last chance on the full text.
            guard let norm = parseCoords(
                content: content, reasoning: reasoning,
                pixelWidth: pixelWidth, pixelHeight: pixelHeight
            ), let point = Self.unpadCanvas(
                norm.x, norm.y,
                pixelWidth: pixelWidth, pixelHeight: pixelHeight
            ) else { return nil }
            return Hit(x: point.0, y: point.1, confidence: 0.7, label: target)
        }

        /// Undo the CoreAI `pad` image strategy: the vision tower sees a
        /// 1024px square canvas with the image aspect-fit and centered, so
        /// model coords (0-1000 over the canvas) map back through the
        /// content rect. Mirrors ImagePreprocessor.preprocessCHWPad.
        static func unpadCanvas(
            _ nx: Double, _ ny: Double,
            pixelWidth: Int, pixelHeight: Int
        ) -> (Double, Double)? {
            let canvas = 1024.0
            let w = Double(pixelWidth), h = Double(pixelHeight)
            guard w > 0, h > 0 else { return nil }
            let scale = min(canvas / w, canvas / h)
            let nw = max(1, Int((w * scale).rounded()))
            let nh = max(1, Int((h * scale).rounded()))
            let ox = (1024 - nw) / 2, oy = (1024 - nh) / 2
            let cx = nx / 1000.0 * canvas, cy = ny / 1000.0 * canvas
            let fx = min(max((cx - Double(ox)) / Double(nw), 0), 1)
            let fy = min(max((cy - Double(oy)) / Double(nh), 0), 1)
            return (fx * w, fy * h)
        }

        func shutdown() {
            process?.terminate()
            process = nil
            baseURL = nil
            backend = .llamaCpp
            modelName = "lfm3cu"
            probed = false
        }
    }

    static func ground(
        _ target: String, in imagePath: String,
        pixelWidth: Int, pixelHeight: Int,
        timeout: TimeInterval = 60
    ) async -> Hit? {
        await Server.shared.ground(
            target, imagePath: imagePath,
            pixelWidth: pixelWidth, pixelHeight: pixelHeight,
            timeout: timeout
        )
    }

    static func shutdown() async {
        await Server.shared.shutdown()
    }

    /// Cheap configured-check for `status`: true when a grounder endpoint is
    /// set via env or a local backend (CoreAI bundle+binary or GGUFs +
    /// llama-server) is present. Does not spawn anything.
    static func isConfigured() -> Bool {
        if let env = ProcessInfo.processInfo.environment["APPLEDIVE_GROUND_URL"],
           !env.isEmpty { return true }
        if ProcessInfo.processInfo.environment["APPLEDIVE_GROUND_BACKEND"] == "coreai",
           Server.coreaiServerBinary() != nil, Server.coreaiBundle() != nil {
            return true
        }
        let dir = NSHomeDirectory() + "/.local/share/appledive/models"
        return FileManager.default.isExecutableFile(
                atPath: "/opt/homebrew/bin/llama-server")
            && FileManager.default.fileExists(
                atPath: dir + "/LFM3-VL-2B-ComputerUse-Q4_K_M.gguf")
            && FileManager.default.fileExists(
                atPath: dir + "/mmproj-LFM3-VL-2B-ComputerUse-F16.gguf")
    }

    // MARK: - coordinate parsing

    /// The model emits 0-1000 normalized coords in whichever format it picks:
    /// {"point":[x,y]}, <points x="N" y="N">, bare [x,y] or bbox
    /// [x1,y1,x2,y2], or free-text "x=N, y=N" in reasoning_content.
    /// Values above 1000 within image bounds are treated as pixels and
    /// rescaled. Returns normalized 0-1000 coords.
    static func parseCoords(
        content: String, reasoning: String,
        pixelWidth: Int, pixelHeight: Int
    ) -> (x: Double, y: Double)? {
        func norm(_ a: Double, _ b: Double) -> (Double, Double)? {
            var x = a, y = b
            if x > 1000, x <= Double(pixelWidth) { x = x * 1000 / Double(pixelWidth) }
            if y > 1000, y <= Double(pixelHeight) { y = y * 1000 / Double(pixelHeight) }
            guard x <= 1000, y <= 1000, x >= 0, y >= 0 else { return nil }
            return (x, y)
        }

        for text in [content, reasoning] {
            // {"point": [x, y]} or <points ... x="N" ... y="N">
            if let r = firstMatch(#""point"\s*:\s*\[\s*(\d+)\s*,\s*(\d+)\s*\]"#, in: text)
                ?? attrPair(#"<points?[^>]*>"#, in: text) {
                return norm(r.0, r.1)
            }
            // bare [x, y] or bbox [x1, y1, x2, y2] -> center
            if let nums = arrayNumbers(in: text), !nums.isEmpty {
                if nums.count >= 4 {
                    return norm((nums[0] + nums[2]) / 2, (nums[1] + nums[3]) / 2)
                }
                if nums.count == 2 {
                    return norm(nums[0], nums[1])
                }
            }
        }
        // free-text fallback: "x=99, y=122"
        for text in [reasoning, content] {
            if let r = firstMatch(#"x\s*=\s*(\d{1,4})\s*,?\s*y\s*=\s*(\d{1,4})"#, in: text) {
                return norm(r.0, r.1)
            }
        }
        return nil
    }

    private static func firstMatch(_ pattern: String, in text: String) -> (Double, Double)? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges >= 3,
              let a = rangeDouble(m.range(at: 1), in: text),
              let b = rangeDouble(m.range(at: 2), in: text)
        else { return nil }
        return (a, b)
    }

    /// x="N" and y="N" attributes inside the first <points ...> tag,
    /// regardless of attribute order.
    private static func attrPair(_ tagPattern: String, in text: String) -> (Double, Double)? {
        guard let tagRe = try? NSRegularExpression(pattern: tagPattern),
              let tm = tagRe.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        let tag = String(text[Range(tm.range, in: text)!])
        func attr(_ name: String) -> Double? {
            guard let re = try? NSRegularExpression(
                    pattern: "\\b\(name)=\"(\\d+)\""),
                  let m = re.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)),
                  let r = Range(m.range(at: 1), in: tag)
            else { return nil }
            return Double(tag[r])
        }
        guard let x = attr("x"), let y = attr("y") else { return nil }
        return (x, y)
    }

    /// First bracketed number list in the text: [a, b] or [a, b, c, d].
    private static func arrayNumbers(in text: String) -> [Double]? {
        guard let re = try? NSRegularExpression(
                pattern: #"\[\s*(\d{1,4})\s*,\s*(\d{1,4})(?:\s*,\s*(\d{1,4})\s*,\s*(\d{1,4}))?\s*\]"#),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        var out: [Double] = []
        for i in 1..<m.numberOfRanges {
            if m.range(at: i).location != NSNotFound,
               let d = rangeDouble(m.range(at: i), in: text) {
                out.append(d)
            }
        }
        return out.isEmpty ? nil : out
    }

    private static func rangeDouble(_ range: NSRange, in text: String) -> Double? {
        guard let r = Range(range, in: text) else { return nil }
        return Double(text[r])
    }
}
