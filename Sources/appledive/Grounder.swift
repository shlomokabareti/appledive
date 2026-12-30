import Foundation

/// Local specialist GUI-grounding VLM: Liquid AI LFM3-VL-2B-ComputerUse
/// served by `llama-server` (GGUF + mmproj, OpenAI-compatible API).
///
/// Measured on benchmarks/ground.py (TextEdit, AX ground truth):
///   11/15 hits (73%) at ~1.4s median — vs UI-TARS-7B 67% @ 11.4s,
///   Qwen3-VL-2B 17%, fm/AFM 0/38. This is the model tier of the locate
/// cascade; AX and OCR still run first because they're free and instant.
///
/// Server management mirrors Eyes.Serve: lazy spawn on first use, env
/// override via APPLEDIVE_GROUND_URL, graceful nil when unavailable.
///
/// Model files (download once):
///   ~/.local/share/appledive/models/LFM3-VL-2B-ComputerUse-Q4_K_M.gguf
///   ~/.local/share/appledive/models/mmproj-LFM3-VL-2B-ComputerUse-F16.gguf
/// from https://huggingface.co/Uddipan242/LFM3-VL-2B-ComputerUse (gguf/)
enum Grounder {

    struct Hit: Sendable {
        /// Pixel coordinates of the element center in the source image.
        var x: Double
        var y: Double
        var confidence: Double
        var label: String
    }

    // MARK: - server lifecycle

    private actor Server {
        static let shared = Server()

        private var process: Process?
        private var baseURL: String?
        private var probed = false

        private static let candidatePorts = [8766, 8767, 8768, 8769, 8770]
        private static let modelDir = NSHomeDirectory()
            + "/.local/share/appledive/models"
        private static let modelGGUF = modelDir
            + "/LFM3-VL-2B-ComputerUse-Q4_K_M.gguf"
        private static let mmprojGGUF = modelDir
            + "/mmproj-LFM3-VL-2B-ComputerUse-F16.gguf"

        /// Resolve the endpoint: APPLEDIVE_GROUND_URL wins (assumes the
        /// caller already runs a compatible server); otherwise lazy-spawn
        /// llama-server when the binary and GGUFs are present.
        private func ensure() async -> String? {
            if probed { return baseURL }
            probed = true
            if let env = ProcessInfo.processInfo.environment["APPLEDIVE_GROUND_URL"],
               !env.isEmpty {
                baseURL = env
                return baseURL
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
                    baseURL = "http://127.0.0.1:\(p)"
                    return baseURL
                }
                if await spawn(port: p) {
                    baseURL = "http://127.0.0.1:\(p)"
                    return baseURL
                }
            }
            return nil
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
            let body: [String: Any] = [
                "model": "lfm3cu",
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

        func shutdown() {
            process?.terminate()
            process = nil
            baseURL = nil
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
    /// set via env or the local GGUFs + llama-server binary are present.
    /// Does not spawn anything.
    static func isConfigured() -> Bool {
        if let env = ProcessInfo.processInfo.environment["APPLEDIVE_GROUND_URL"],
           !env.isEmpty { return true }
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
