import Foundation

/// Cascade locator: find a UI element by natural-language description.
///
/// Order matters — cheapest and most precise first:
///   1. AX  — snapshot tree names + bounds. Instant, exact, returns a ref
///      that headless actions can use directly. Covers ~all labeled native UI.
///   2. OCR — Vision text boxes + fuzzy match. Covers labeled web/canvas UI
///      where the AX tree is sparse or untrustworthy. Benchmark: 86% precision
///      when it fires, ~18% coverage alone — hence it's second, not first.
///   3. model — local specialist VLM (LFM3-VL-2B-ComputerUse via llama.cpp,
///      lazy-spawned; benchmark 73% @ ~1.4s) with fm/AFM as last resort
///      (measured 0/38 — kept only for experimentation). Off by default via
///      `useModel`; the harness agent's own vision on `look` remains the
///      real fallback for unlabeled targets.
enum Locate {

    struct Hit: Sendable {
        /// "ax" | "ocr" | "model"
        var via: String
        /// AX ref when found through the accessibility tree.
        var ref: String?
        /// Window-relative point in screen points (best-effort for AX hits on
        /// apps with content-space bounds; exact for OCR/model pixel hits).
        var x: Double
        var y: Double
        var label: String
        /// 0...1 self-reported confidence.
        var confidence: Double
        var windowId: String?
        /// Temp screenshot path the caller must delete (ocr/model paths only).
        var shotPath: String?
    }

    // MARK: - text matching

    static func normalize(_ s: String) -> [String] {
        s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Token-coverage + containment score in [0,1].
    static func similarity(_ target: String, _ candidate: String) -> Double {
        let t = normalize(target)
        let cTokens = normalize(candidate)
        let cSet = Set(cTokens)
        guard !t.isEmpty, !cSet.isEmpty else { return 0 }
        let tSet = Set(t)
        let coverage = Double(tSet.intersection(cSet).count) / Double(tSet.count)
        let tn = t.joined(separator: " ")
        let cn = cTokens.joined(separator: " ")
        var seq = 0.0
        if tn.count >= 4, cn.count >= 4 {
            seq = levenshteinRatio(tn, cn)
        }
        let contains = cn.contains(tn) || tn.contains(cn) ? 0.95 : 0.0
        return max(coverage, seq, contains)
    }

    /// Normalized Levenshtein similarity (1 - dist/maxLen).
    static func levenshteinRatio(_ a: String, _ b: String) -> Double {
        let aa = Array(a), bb = Array(b)
        guard !aa.isEmpty, !bb.isEmpty else { return 0 }
        var prev = Array(0...bb.count)
        for i in 1...aa.count {
            var cur = [i] + Array(repeating: 0, count: bb.count)
            for j in 1...bb.count {
                let cost = aa[i - 1] == bb[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            prev = cur
        }
        return 1.0 - Double(prev[bb.count]) / Double(max(aa.count, bb.count))
    }

    // MARK: - cascade

    /// Locate `target` in `app`. Returns the hit plus near-miss hints for the
    /// failure message (closest candidates each tier saw, even below
    /// threshold). `useModel` enables the VLM last resort; off by default.
    static func find(
        app: String,
        target: String,
        maxSide: Int = 1600,
        useModel: Bool = false
    ) async throws -> (Hit?, [String]) {
        var hints: [String] = []
        let ax = try await viaAX(app: app, target: target)
        if let hit = ax.0 { return (hit, []) }
        if let hint = ax.1 { hints.append(hint) }
        let ocr = try await viaOCR(app: app, target: target, maxSide: maxSide)
        if let hit = ocr.0 { return (hit, []) }
        if let hint = ocr.1 { hints.append(hint) }
        if useModel {
            if let hit = try await viaModel(app: app, target: target, maxSide: maxSide) {
                return (hit, [])
            }
        }
        return (nil, hints)
    }

    // MARK: 1. accessibility tree

    private struct AXElement {
        var ref: String
        var role: String
        var name: String
        var x: Double, y: Double, w: Double, h: Double
    }

    private static func viaAX(app: String, target: String) async throws -> (Hit?, String?) {
        guard let data = try await Desktop.data(
            ["snapshot", "-i", "--include-bounds", "--app", app], timeout: 30
        ) as? [String: Any],
            let tree = data["tree"] as? [String: Any] else { return (nil, nil) }

        // Refs returned here resolve through the same snapshot — record the
        // app so ref-scoped actions get per-app policy + verification.
        if let sid = data["snapshot_id"] as? String {
            await Policy.RefIndex.shared.record(snapshotId: sid, app: app)
        }

        // Window rect for window-relative coords (tree.bounds mirrors it).
        var wx = 0.0, wy = 0.0
        if let b = tree["bounds"] as? [String: Any] {
            wx = b["x"] as? Double ?? 0
            wy = b["y"] as? Double ?? 0
        }
        var windowId: String?
        if let wins = try? await Desktop.data(["list-windows", "--app", app]) as? [[String: Any]],
           let win = Capture.pickWindow(wins, app: app) {
            windowId = win["id"] as? String
        }

        var elements: [AXElement] = []
        func walk(_ node: [String: Any]) {
            if let ref = node["ref_id"] as? String,
               let name = node["name"] as? String, !name.isEmpty,
               let b = node["bounds"] as? [String: Any],
               let w = b["width"] as? Double, let h = b["height"] as? Double,
               w >= 8, h >= 8 {
                elements.append(AXElement(
                    ref: ref,
                    role: node["role"] as? String ?? "",
                    name: name,
                    x: b["x"] as? Double ?? 0, y: b["y"] as? Double ?? 0,
                    w: w, h: h
                ))
            }
            for child in node["children"] as? [[String: Any]] ?? [] { walk(child) }
        }
        walk(tree)

        var best: (score: Double, el: AXElement)?
        for el in elements {
            // Try the name and name+role phrasing ("bold checkbox").
            let s = max(
                similarity(target, el.name),
                similarity("\(target) \(el.role)", el.name),
                similarity(target, "\(el.role) \(el.name)")
            )
            if s > (best?.score ?? -1) { best = (s, el) }
        }
        guard let (score, el) = best else { return (nil, nil) }
        guard score >= 0.55 else {
            guard score > 0.25 else { return (nil, nil) }
            return (nil, "closest AX match: \(el.role) \"\(el.name)\" (score \(String(format: "%.2f", score)))")
        }
        return (Hit(
            via: "ax", ref: el.ref,
            x: el.x + el.w / 2 - wx, y: el.y + el.h / 2 - wy,
            label: "\(el.role) \"\(el.name)\"",
            confidence: score, windowId: windowId, shotPath: nil
        ), nil)
    }

    // MARK: 2. OCR text boxes

    private static func viaOCR(
        app: String, target: String, maxSide: Int
    ) async throws -> (Hit?, String?) {
        let shot = try await Capture.screenshot(app: app, screen: nil, maxSide: maxSide)
        defer { try? FileManager.default.removeItem(atPath: shot.path) }
        guard shot.windowId != nil, shot.windowWidth > 0 else { return (nil, nil) }

        let lines: [OCR.Line]
        do {
            lines = try OCR.recognize(pngAt: shot.path)
        } catch {
            return (nil, nil)
        }
        var best: (score: Double, line: OCR.Line)?
        for line in lines where line.text.count >= 2 {
            let s = similarity(target, line.text)
            if s > (best?.score ?? -1) { best = (s, line) }
        }
        guard let (score, line) = best else { return (nil, nil) }
        guard score >= 0.6 else {
            guard score > 0.3 else { return (nil, nil) }
            return (nil, "closest OCR text: \"\(line.text)\" (score \(String(format: "%.2f", score)))")
        }
        let s = Capture.scale(of: shot)
        return (Hit(
            via: "ocr", ref: nil,
            x: (line.x + line.w / 2) / s,
            y: (line.y + line.h / 2) / s,
            label: "\"\(line.text)\"",
            confidence: score, windowId: shot.windowId, shotPath: nil
        ), nil)
    }

    // MARK: 3. specialist VLM (opt-in)

    private static func viaModel(
        app: String, target: String, maxSide: Int
    ) async throws -> Hit? {
        let shot = try await Capture.screenshot(app: app, screen: nil, maxSide: maxSide)
        guard shot.windowId != nil, shot.windowWidth > 0 else {
            try? FileManager.default.removeItem(atPath: shot.path)
            return nil
        }
        // Primary: local specialist grounder (LFM3-VL-2B-ComputerUse).
        // Fallback: fm/AFM (measured 0% on grounding, kept for completeness).
        var point: (Double, Double)?
        var confidence = 0.7, label = target
        if let g = await Grounder.ground(
            target, in: shot.path,
            pixelWidth: shot.pixelWidth, pixelHeight: shot.pixelHeight
        ) {
            point = Capture.windowRelativePoint(x: g.x, y: g.y, in: shot)
            confidence = g.confidence
            if !g.label.isEmpty { label = g.label }
        } else if let hit = try? await Eyes.ground(target, in: shot.path) {
            point = Capture.windowRelativePoint(
                x: Double(hit.x), y: Double(hit.y), in: shot
            )
            confidence = hit.confidence
            if !hit.label.isEmpty { label = hit.label }
        }
        guard let (rx, ry) = point else {
            try? FileManager.default.removeItem(atPath: shot.path)
            return nil
        }
        return Hit(
            via: "model", ref: nil, x: rx, y: ry,
            label: label, confidence: confidence,
            windowId: shot.windowId, shotPath: shot.path // caller deletes
        )
    }
}
