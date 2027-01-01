import Foundation
import MCP

// MARK: - Result helpers

private func ok(_ text: String) -> CallTool.Result {
    CallTool.Result(content: [.text(text)])
}

private func fail(_ text: String) -> CallTool.Result {
    CallTool.Result(content: [.text(text)], isError: true)
}

/// Pretty-printed JSON text for structured agent-desktop payloads.
private func jsonText(_ value: Any) -> String {
    guard let data = try? JSONSerialization.data(
        withJSONObject: value, options: [.prettyPrinted, .sortedKeys]
    ) else { return String(describing: value) }
    return String(decoding: data, as: UTF8.self)
}

/// Mutating tools whose effect should be verified by a before/after pixel
/// diff of the target window. App-scoped only — display-wide diffs are too
/// noisy (menu-bar clock, other apps' windows).
private let screenVerifiedTools: Set<String> = [
    "click", "type", "press", "scroll", "set_value", "select", "toggle",
    "right_click", "set_expanded", "scroll_to", "focus", "drag",
    "window.minimize", "window.maximize", "window.move", "window.resize",
    "window.focus", "window.restore", "quit",
]

/// agent-desktop commands that never change UI/app state — inside `batch`
/// these pass policy for free; everything else is treated as a mutation and
/// checked per resolved app before the batch runs.
private let batchReadOnlyCommands: Set<String> = [
    "snapshot", "find", "get", "is", "screenshot",
    "list-windows", "list-displays", "list-apps", "list-surfaces",
    "list-notifications", "clipboard-get", "wait",
    "status", "permissions", "version", "skills",
]

/// Minimal JSON value for pass-through args (batch entries re-serialize
/// verbatim to agent-desktop).
private enum AnyJSON: Decodable, Sendable {
    case string(String)
    case int(Int)
    case number(Double)
    case bool(Bool)
    case array([AnyJSON])
    case object([String: AnyJSON])
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let i = try? c.decode(Int.self) { self = .int(i); return }
        if let n = try? c.decode(Double.self) { self = .number(n); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let a = try? c.decode([AnyJSON].self) { self = .array(a); return }
        self = .object(try c.decode([String: AnyJSON].self))
    }

    var any: Any {
        switch self {
        case .string(let s): return s
        case .int(let i): return i
        case .number(let n): return n
        case .bool(let b): return b
        case .array(let a): return a.map(\.any)
        case .object(let o): return o.mapValues(\.any)
        case .null: return NSNull()
        }
    }
}

/// Collect `@<snapshot>:eN` ref strings anywhere inside a batch entry's args.
private func batchRefs(_ value: AnyJSON, into refs: inout Set<String>) {
    switch value {
    case .string(let s):
        if s.hasPrefix("@"), s.contains(":") { refs.insert(s) }
    case .array(let a):
        for v in a { batchRefs(v, into: &refs) }
    case .object(let o):
        for v in o.values { batchRefs(v, into: &refs) }
    case .int, .number, .bool, .null: break
    }
}

/// window_id → app_name map for policy checks on batch entries.
private func batchWindowApps() async -> [String: String] {
    guard let wins = try? await Desktop.data(["list-windows"], timeout: 10)
            as? [[String: Any]] else { return [:] }
    var map: [String: String] = [:]
    for w in wins {
        if let id = w["id"] as? String, let app = w["app_name"] as? String {
            map[id] = app
        }
    }
    return map
}

/// Run a mutating tool body and append an audit record either way.
/// Also verifies screen-changing tools (pixel diff of the target window,
/// unless APPLEDIVE_VERIFY=0) and records every call in the action journal,
/// which flags identical-action streaks back to the client.
private func audited(
    _ tool: String,
    app: String?,
    agent: String? = nil,
    detail: String,
    _ body: () async throws -> CallTool.Result
) async throws -> CallTool.Result {
    let verifyEnabled = ProcessInfo.processInfo.environment["APPLEDIVE_VERIFY"] != "0"
    let signature = "\(tool)|\(app ?? "-")|\(detail)"
    var before: Fingerprint? = nil
    if verifyEnabled, screenVerifiedTools.contains(tool), let app {
        before = await Change.fingerprint(app: app)
        if ProcessInfo.processInfo.environment["APPLEDIVE_DEBUG"] == "1" {
            FileHandle.standardError.write(Data("[verify] \(tool) app=\(app) before=\(before == nil ? "nil" : "ok")\n".utf8))
        }
    }
    let started = Date()
    do {
        var result = try await body()
        Policy.audit(tool: tool, app: app, agent: agent, detail: detail, outcome: "ok")

        var notes: [String] = []
        var changed: Bool? = nil
        if let before {
            try? await Task.sleep(nanoseconds: 150_000_000)
            let report = await Change.report(before: before, app: app, elapsed: Date().timeIntervalSince(started))
            notes.append(report.0)
            changed = report.1
        }
        let streak = await Journal.shared.note(
            tool: tool, app: app, signature: signature, outcome: "ok", changed: changed
        )
        if streak >= 3 {
            notes.append("repeat: identical action ×\(streak) within 20s — if nothing is changing, verify state (inspect/wait/snapshot) before retrying")
        }
        if !notes.isEmpty {
            result = CallTool.Result(
                content: result.content + notes.map { .text($0) },
                isError: result.isError
            )
        }
        return result
    } catch {
        Policy.audit(tool: tool, app: app, agent: agent, detail: detail, outcome: "error: \(error.localizedDescription)")
        _ = await Journal.shared.note(tool: tool, app: app, signature: signature, outcome: "error", changed: nil)
        throw error
    }
}

/// Record a snapshot's app against its id so ref-scoped actions can be
/// checked against per-app policy later. `app` overrides the payload's own
/// `app` field — `find` responses carry snapshot_id but not the app name.
private func recordSnapshot(_ data: Any?, app: String? = nil) async {
    guard let dict = data as? [String: Any] else { return }
    guard let sid = dict["snapshot_id"] as? String,
          let appName = app ?? dict["app"] as? String else { return }
    await Policy.RefIndex.shared.record(snapshotId: sid, app: appName)
}

/// Last `state` frame per scope, so repeat reads can say "unchanged" instead
/// of making the driving agent re-derive a situation it already saw.
private actor StateMemory {
    static let shared = StateMemory()
    private var frames: [String: (GrayFrame, Date)] = [:]

    /// Diff `frame` against the stored one for `scope`, store the new frame,
    /// and return a one-line report. First sight of a scope reports "new".
    /// `maskTopRows` excludes a top strip (menu-bar clock on display shots).
    func note(_ frame: GrayFrame, scope: String, maskTopRows: Int = 0) -> String {
        let now = Date()
        guard let prev = frames[scope] else {
            frames[scope] = (frame, now)
            return "screen: first observation of \(scope)"
        }
        frames[scope] = (frame, now)
        let elapsed = now.timeIntervalSince(prev.1)
        let d = Change.diff(prev.0, frame, maskTopRows: maskTopRows)
        if d.changed {
            var line = String(format: "screen: changed (%.1f%% px, %.0fs ago)", d.fraction * 100, elapsed)
            if let r = d.dirtyRect {
                line += String(format: " dirty=%.0f,%.0f %.0fx%.0f", r.origin.x, r.origin.y, r.width, r.height)
            }
            return line
        }
        return String(format: "screen: UNCHANGED since %.0fs ago — do not repeat the last action blindly", elapsed)
    }
}

/// Depth-first collect of ref-bearing nodes from an agent-desktop snapshot tree.
private func axElements(_ node: [String: Any], into out: inout [[String: Any]]) {
    if node["ref_id"] is String { out.append(node) }
    for child in node["children"] as? [[String: Any]] ?? [] {
        axElements(child, into: &out)
    }
}

// MARK: - Argument types

private struct EmptyArgs: Decodable, Sendable {}

private struct LookArgs: Decodable, Sendable {
    var app: String?
    var screen: Int?
    var question: String?
    var maxSide: Int?
}

private struct SnapshotArgs: Decodable, Sendable {
    var app: String
}

private struct StateArgs: Decodable, Sendable {
    var app: String?
    var screen: Int?
    var maxLines: Int?
    var maxElements: Int?
}

private struct FindArgs: Decodable, Sendable {
    var app: String?
    var role: String?
    var name: String?
    var text: String?
    var value: String?
    var description: String?
    var exact: Bool?
}

private struct LocateArgs: Decodable, Sendable {
    var app: String
    var target: String
    var maxSide: Int?
    var model: Bool?
}

private struct OcrArgs: Decodable, Sendable {
    var app: String?
    var screen: Int?
    var query: String?
    var maxSide: Int?
}

private struct JudgeArgs: Decodable, Sendable {
    /// JSON object of named questions in d1's schema, e.g.
    /// {"done": {"type":"noul","instructions":"Is the task complete?"},
    ///  "next": {"type":"choice","instructions":"What next?",
    ///           "criteria":{"wait":"...","click_save":"..."}}}
    var questions: String
    var state: String?
    var app: String?
    var maxSide: Int?
    var abstainBelow: Double?
    var scoreReadout: String?
}

private struct ClickArgs: Decodable, Sendable {
    var ref: String?
    var app: String?
    var target: String?
    var x: Double?
    var y: Double?
    var button: String?
    var double: Bool?
    var maxSide: Int?
    var model: Bool?
}

private struct TypeArgs: Decodable, Sendable {
    var ref: String
    var text: String
    var submit: Bool?
    var app: String?
}

private struct PressArgs: Decodable, Sendable {
    var combo: String
    var app: String?
    var force: Bool?
}

private struct ScrollArgs: Decodable, Sendable {
    var ref: String
    var direction: String?
    var amount: Int?
}

private struct RefValueArgs: Decodable, Sendable {
    var ref: String
    var value: String
}

private struct ToggleArgs: Decodable, Sendable {
    var ref: String
    var state: String?
}

private struct RefArgs: Decodable, Sendable {
    var ref: String
}

private struct WaitArgs: Decodable, Sendable {
    var ms: Int?
    var text: String?
    var app: String?
    var element: String?
    var window: String?
    var surface: String?
    var event: String?
    var menu: Bool?
    var menuClosed: Bool?
    var notification: Bool?
    var predicate: String?
    var value: String?
    var windowId: String?
    var screen: Bool?
    var display: Int?
    var screenTimeout: Int?
}

private struct DragArgs: Decodable, Sendable {
    var fromRef: String?
    var toRef: String?
}

private struct OpenArgs: Decodable, Sendable {
    var app: String?
    var url: String?
    var path: String?
    var arguments: [String]?
}

private struct DecideArgs: Decodable, Sendable {
    var question: String
    var app: String?
    var screen: Int?
    var maxSide: Int?
}

private struct PolicyArgs: Decodable, Sendable {
    var app: String?
}

private struct InspectArgs: Decodable, Sendable {
    var ref: String
    var property: String?
}

private struct AppsArgs: Decodable, Sendable {
    var app: String?
}

private struct SurfacesArgs: Decodable, Sendable {
    var app: String?
    var windowId: String?
}

private struct NotificationsArgs: Decodable, Sendable {
    var action: String?
    var index: Int?
    var name: String?
    var app: String?
    var text: String?
    var limit: Int?
    var expectedApp: String?
    var expectedTitle: String?
}

private struct SetExpandedArgs: Decodable, Sendable {
    var ref: String
    var expanded: Bool
}

private struct WindowArgs: Decodable, Sendable {
    var action: String
    var app: String?
    var windowId: String?
    var title: String?
    var x: Double?
    var y: Double?
    var width: Double?
    var height: Double?
}

private struct ClipboardArgs: Decodable, Sendable {
    var action: String
    var text: String?
    var format: String?
    var image: String?
    var fileUrl: [String]?
    var out: String?
}

private struct QuitArgs: Decodable, Sendable {
    var app: String
    var windowId: String?
    var force: Bool?
}

private struct SystemSurfaceArgs: Decodable, Sendable {
    var surface: String
}

private struct BatchEntry: Decodable, Sendable {
    var command: String
    var args: [String: AnyJSON]?
}

private struct BatchArgs: Decodable, Sendable {
    var commands: [BatchEntry]
    var stopOnError: Bool?
    var timeoutMs: Int?
    var force: Bool?
}

private struct ListenArgs: Decodable, Sendable {
    var timeoutMs: Int?
    var silenceMs: Int?
    var language: String?
}

private struct SpeakArgs: Decodable, Sendable {
    var text: String
    var rate: Double?
    var voice: String?
}

// MARK: - Schema helpers

private func prop(_ type: String, _ description: String? = nil) -> Value {
    var obj: [String: Value] = ["type": .string(type)]
    if let description { obj["description"] = .string(description) }
    return .object(obj)
}

private func schema(_ properties: [String: Value], required: [String] = []) -> Value {
    var obj: [String: Value] = [
        "type": .string("object"),
        "properties": .object(properties),
    ]
    if !required.isEmpty {
        obj["required"] = .array(required.map { .string($0) })
    }
    return .object(obj)
}

private func emptySchema() -> Value { schema([:]) }

private let refProp = prop("string", "Qualified ref like @s1abc:e12 (from snapshot/find)")
private let appProp = prop("string", "Application name (e.g. \"Safari\")")
private let maxSideProp = prop("integer", "Downscale longest edge to N pixels (default 1600, 0 = full res)")

// MARK: - Shared flows

// MARK: - Registration

func registerTools(on server: Server) async {
    let cloud = Policy.cloudMode

    // MARK: read-only primitives

    await server.addTool(
        Tool(
            name: "status",
            description: "Health check: agent-desktop permissions/session, on-device model (fm) availability + model name, policy mode, audit log path.",
            inputSchema: emptySchema()
        ),
        arguments: EmptyArgs.self
    ) { _, ctx in
        let ad = try await Desktop.json(["status"], timeout: 10)
        let adData = ad["data"] ?? ad
        let cloud = Policy.cloudMode
        let fmLine = cloud ? "disabled (cloud mode)"
            : (await Eyes.isAvailable()
                ? "available (\(await Eyes.modelName()))"
                : await Eyes.unavailableReason())
        let d1Base = ProcessInfo.processInfo.environment["APPLEDIVE_D1_URL"]
            ?? "http://127.0.0.1:8095"
        var d1Req = URLRequest(url: URL(string: d1Base + "/health")!)
        d1Req.timeoutInterval = 1.5
        let d1Line = cloud ? "disabled (cloud mode)"
            : ((try? await URLSession.shared.data(for: d1Req)) != nil
                ? "up (\(d1Base))" : "down — judge unavailable (start llama-server d1-2B)")
        let cfg = Policy.loadConfig()
        let client = ctx.clientInfo?.name ?? "unknown"
        return ok("""
        client: \(client)
        mode: \(cloud ? "cloud — local models disabled (APPLEDIVE_CLOUD=1)" : "local")
        agent-desktop: \(jsonText(adData))

        eyes (fm / Foundation Models): \(fmLine)
        grounder (LFM3-VL-2B-ComputerUse): \(cloud ? "disabled (cloud mode)" : (Grounder.isConfigured() ? "configured (CoreAI llm-server, lazy-spawn)" : "not configured — set APPLEDIVE_GROUND_URL or export a CoreAI bundle"))
        decision (d1-2B): \(d1Line)
        policy: global=\(Policy.globalMode.rawValue), headed=\(Policy.headedEnabled), \
        allowApps=\(cfg.allowApps?.joined(separator: ",") ?? "*"), \
        denyApps=\(cfg.denyApps?.joined(separator: ",") ?? "-"), \
        readonlyApps=\(cfg.readonlyApps?.joined(separator: ",") ?? "-")
        config: \(Policy.configURL.path)
        """)
    }

    await server.addTool(
        Tool(
            name: "windows",
            description: "List application windows with ids, titles, bounds (points), focus and visibility.",
            inputSchema: emptySchema()
        ),
        arguments: EmptyArgs.self
    ) { _, _ in
        let data = try await Desktop.data(["list-windows"], timeout: 10)
        return ok(data.map(jsonText) ?? "[]")
    }

    await server.addTool(
        Tool(
            name: "look",
            description: cloud
                ? "Screenshot the screen or one app's window; returns the image. Images are downscaled to maxSide px (default 1600) — coordinates in the image map to window points via the reported scale. Cloud mode: no on-device answers — inspect the image yourself."
                : "Screenshot the screen or one app's window; returns the image plus optional on-device answer to `question`. Images are downscaled to maxSide px (default 1600) — coordinates in the image map to window points via the reported scale.",
            inputSchema: schema([
                "app": appProp,
                "screen": prop("integer", "Display index (0 = primary). Ignored when app is set."),
                "question": prop("string", cloud ? "Ignored in cloud mode — inspect the image yourself" : "Optional question about the screenshot, answered on-device."),
                "maxSide": maxSideProp,
            ])
        ),
        arguments: LookArgs.self
    ) { args, _ in
        let shot = try await Capture.screenshot(
            app: args.app, screen: args.screen, maxSide: args.maxSide ?? 1600
        )
        defer { try? FileManager.default.removeItem(atPath: shot.path) }

        guard let png = try? Data(contentsOf: URL(fileURLWithPath: shot.path)) else {
            return fail("screenshot file unreadable: \(shot.path)")
        }

        var notes = ["image: \(shot.pixelWidth)x\(shot.pixelHeight) px"]
        if let app = args.app {
            notes.append("window: \(shot.windowTitle ?? app) (\(shot.windowId ?? "no-id"))")
            if shot.windowWidth > 0 {
                let s = Capture.scale(of: shot)
                notes.append("window bounds: \(Int(shot.windowWidth))x\(Int(shot.windowHeight)) pt — image px ÷ \(String(format: "%.3f", s)) = window-relative points")
            }
        } else {
            notes.append("full display capture")
        }

        var content: [Tool.Content] = [
            .image(png, mimeType: "image/png"),
            .text(notes.joined(separator: "\n")),
        ]

        if let question = args.question {
            if Policy.cloudMode {
                content.append(.text("note: on-device answers disabled in cloud mode — inspect the image yourself"))
            } else {
                do {
                    let answer = try await Eyes.ask(question, imagePath: shot.path)
                    content.append(.text("on-device answer: \(answer)"))
                } catch {
                    content.append(.text("on-device answer unavailable: \(error.localizedDescription)"))
                }
            }
        } else if !Policy.cloudMode, !(await Eyes.isAvailable()) {
            content.append(.text("note: on-device eyes offline — \(await Eyes.unavailableReason())"))
        }
        return CallTool.Result(content: content)
    }

    await server.addTool(
        Tool(
            name: "state",
            description: """
            One-call situation report — the cheap per-turn read for the driving
            agent. Returns the focused window, on-screen text (Vision OCR with
            window-relative points), interactive AX elements with refs, and
            whether the screen changed since the last state call on this
            scope. Text only, ~1KB; use `look` only when pixels are needed.
            """,
            inputSchema: schema([
                "app": appProp,
                "screen": prop("integer", "Display index when no app window is involved (0 = primary)."),
                "maxLines": prop("integer", "Max OCR lines (default 40)"),
                "maxElements": prop("integer", "Max AX elements (default 30)"),
            ])
        ),
        arguments: StateArgs.self
    ) { args, _ in
        // Resolve scope: named app, else whatever window is focused.
        var app = args.app
        var windowId: String? = nil
        var windowTitle: String? = nil
        if let raw = try? await Desktop.data(["list-windows"], timeout: 10),
           let wins = raw as? [[String: Any]] {
            let focused = wins.first { ($0["is_focused"] as? Bool) == true }
            if app == nil { app = focused?["app_name"] as? String }
            if let app {
                let mine = wins.first {
                    ($0["app_name"] as? String) == app
                        && ($0["is_focused"] as? Bool) == true
                } ?? wins.first {
                    ($0["app_name"] as? String) == app
                        && ($0["visible"] as? Bool) == true
                }
                windowId = mine?["id"] as? String
                windowTitle = mine?["title"] as? String
            }
        }

        let shot: Capture.Shot
        do {
            shot = try await Capture.screenshot(
                app: app, screen: args.screen, maxSide: 1600, windowId: windowId
            )
        } catch {
            return fail("state: capture failed — \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(atPath: shot.path) }

        var lines: [String] = []
        if let app {
            lines.append("app: \(app)\(windowTitle.map { " — \"\($0)\"" } ?? "")\(windowId.map { " (\($0))" } ?? "")")
        } else {
            lines.append("scope: display \(args.screen ?? 0) (no app window)")
        }

        // Change-since-last-read on the same frame OCR uses.
        if let gray = Change.grayFrame(pngAt: shot.path) {
            let scope = app ?? "display:\(args.screen ?? 0)"
            // Display captures: mask the top strip (menu-bar clock).
            let mask = app == nil ? gray.height / 8 : 0
            lines.append(await StateMemory.shared.note(
                gray, scope: scope, maskTopRows: mask))
        }

        // On-screen text, reading order, window-relative points.
        do {
            let ocrLines = try OCR.recognize(pngAt: shot.path)
                .sorted { ($0.y, $0.x) < ($1.y, $1.x) }
            let maxLines = args.maxLines ?? 40
            let shown = Array(ocrLines.prefix(maxLines))
            let unit = shot.windowWidth > 0 ? "pt" : "px"
            let body = shown.map { l -> String in
                let (px, py) = Capture.windowRelativePoint(x: l.x + l.w / 2, y: l.y + l.h / 2, in: shot)
                let text = l.text.replacingOccurrences(of: "\n", with: " ")
                return "- \"\(text)\" @(\(Int(px)),\(Int(py))\(unit))"
            }
            lines.append("text (\(shown.count) of \(ocrLines.count) lines):")
            lines.append(contentsOf: body)
            if ocrLines.count > maxLines {
                lines.append("… \(ocrLines.count - maxLines) more lines — raise maxLines or use `ocr query:`")
            }
        } catch {
            lines.append("text: OCR failed — \(error.localizedDescription)")
        }

        // Interactive AX elements with usable refs.
        if let app {
            do {
                let snap = try await Desktop.data(
                    ["snapshot", "-i", "--app", app], timeout: 30
                )
                await recordSnapshot(snap, app: app)
                if let dict = snap as? [String: Any],
                   let tree = dict["tree"] as? [String: Any] {
                    var all: [[String: Any]] = []
                    axElements(tree, into: &all)
                    let maxEl = args.maxElements ?? 30
                    let shown = Array(all.prefix(maxEl))
                    lines.append("elements (AX, \(shown.count) of \(all.count)):")
                    for e in shown {
                        let role = e["role"] as? String ?? "?"
                        let name = e["name"] as? String ?? ""
                        let value = e["value"] as? String ?? ""
                        let ref = e["ref_id"] as? String ?? ""
                        let states = (e["states"] as? [String])?.joined(separator: ",") ?? ""
                        var desc = "- \(role)"
                        if !name.isEmpty { desc += " \"\(name)\"" }
                        if !value.isEmpty, value != name { desc += " =\"\(value)\"" }
                        if !states.isEmpty { desc += " [\(states)]" }
                        desc += " \(ref)"
                        lines.append(desc)
                    }
                    if all.count > maxEl {
                        lines.append("… \(all.count - maxEl) more — call `snapshot` for the full tree")
                    }
                }
            } catch {
                lines.append("elements: AX snapshot failed — \(error.localizedDescription)")
            }
        }
        return ok(lines.joined(separator: "\n"))
    }

    await server.addTool(
        Tool(
            name: "snapshot",
            description: "Accessibility tree of an app's window with @ref ids (@sXXXX:eN). Use refs with click/type/scroll/set_value — cheaper and more reliable than pixels.",
            inputSchema: schema(["app": appProp], required: ["app"])
        ),
        arguments: SnapshotArgs.self
    ) { args, _ in
        let data = try await Desktop.data(["snapshot", "-i", "--app", args.app], timeout: 45)
        await recordSnapshot(data)
        return ok(data.map(jsonText) ?? #"{"error":"empty response"}"#)
    }

    await server.addTool(
        Tool(
            name: "find",
            description: "Search an app's accessibility tree by role, name, text or value. Returns matching elements with refs.",
            inputSchema: schema([
                "app": appProp,
                "role": prop("string", "Accessibility role: button, textfield, checkbox, link, ..."),
                "name": prop("string", "Accessible name or label"),
                "text": prop("string", "Text in name, value, title or description"),
                "value": prop("string", "Current value"),
                "description": prop("string", "Accessible description"),
                "exact": prop("boolean", "Require exact case-insensitive match"),
            ])
        ),
        arguments: FindArgs.self
    ) { args, _ in
        var cmd = ["find"]
        if let app = args.app { cmd += ["--app", app] }
        if let role = args.role { cmd += ["--role", role] }
        if let name = args.name { cmd += ["--name", name] }
        if let text = args.text { cmd += ["--text", text] }
        if let value = args.value { cmd += ["--value", value] }
        if let desc = args.description { cmd += ["--description", desc] }
        if args.exact == true { cmd.append("--exact") }
        let data = try await Desktop.data(cmd, timeout: 30)
        await recordSnapshot(data, app: args.app)
        return ok(data.map(jsonText) ?? "[]")
    }

    await server.addTool(
        Tool(
            name: "locate",
            description: """
            Find a UI element by description — does NOT click. Cascade: AX tree
            fuzzy-match (returns a usable `ref`) → on-device OCR text match →
            \(cloud ? "(cloud mode: no local VLM — use `look` and ground it yourself)" : "optional local specialist VLM (`model=true`, LFM3-VL-2B-ComputerUse via CoreAI llm-server — benchmark 83% @ ~2s)").
            Returns window-relative points.
            """,
            inputSchema: schema([
                "app": appProp,
                "target": prop("string", "Natural-language description, e.g. \"the Sign in button\""),
                "maxSide": maxSideProp,
                "model": prop("boolean", cloud ? "Ignored in cloud mode (no local models)" : "Also try local specialist VLM grounding as last resort (LFM3-VL-2B via CoreAI, ~2s)"),
            ], required: ["app", "target"])
        ),
        arguments: LocateArgs.self
    ) { args, _ in
        let modelAsked = args.model == true
        let (hit, hints) = try await Locate.find(
            app: args.app, target: args.target,
            maxSide: args.maxSide ?? 1600, useModel: modelAsked && !cloud
        )
        guard let hit else {
            var msg = "could not locate \"\(args.target)\" in \(args.app) via AX tree or OCR"
            if modelAsked && cloud {
                msg += " — model grounding disabled in cloud mode; try `look` and pick coordinates yourself"
            }
            if !hints.isEmpty { msg += "\nnear misses:\n- " + hints.joined(separator: "\n- ") }
            return fail(msg)
        }
        defer { if let p = hit.shotPath { try? FileManager.default.removeItem(atPath: p) } }
        var lines = [
            "via: \(hit.via)",
            "label: \(hit.label)",
            "window-relative point: (\(Int(hit.x)), \(Int(hit.y)))",
            "confidence: \(String(format: "%.2f", hit.confidence))",
        ]
        if let ref = hit.ref { lines.append("ref: \(ref) — prefer click(ref:) over pixels") }
        if let wid = hit.windowId { lines.append("window: \(wid)") }
        if modelAsked && cloud {
            lines.append("note: model=true ignored in cloud mode — resolved via \(hit.via)")
        }
        return ok(lines.joined(separator: "\n"))
    }

    await server.addTool(
        Tool(
            name: "ocr",
            description: "Read all visible text via on-device Vision OCR — deterministic, fast, no model. Returns text lines with pixel bounding boxes. Optional `query` filters lines by substring.",
            inputSchema: schema([
                "app": appProp,
                "screen": prop("integer", "Display index (0 = primary). Ignored when app is set."),
                "query": prop("string", "Case-insensitive substring filter on recognized text"),
                "maxSide": maxSideProp,
            ])
        ),
        arguments: OcrArgs.self
    ) { args, _ in
        let shot = try await Capture.screenshot(
            app: args.app, screen: args.screen, maxSide: args.maxSide ?? 1600
        )
        defer { try? FileManager.default.removeItem(atPath: shot.path) }
        let lines = try OCR.recognize(pngAt: shot.path)
        let filtered = args.query.map { q in
            lines.filter { $0.text.localizedCaseInsensitiveContains(q) }
        } ?? lines
        let payload = filtered.map { line in
            [
                "text": line.text,
                "x": Int(line.x), "y": Int(line.y),
                "w": Int(line.w), "h": Int(line.h),
                "confidence": Double(line.confidence),
            ] as [String: Any]
        }
        return ok("""
        \(filtered.count) of \(lines.count) lines\(args.app.map { " in \($0)" } ?? "")
        \(jsonText(payload))
        """)
    }

    // MARK: actuation primitives

    await server.addTool(
        Tool(
            name: "click",
            description: """
            Click something. Paths:
            - `ref`: accessibility element from snapshot/find (preferred — headless, no focus theft).
            - `app` + `target`: on-device grounding of a description → pixel click (canvas/Electron apps).
            - `app` + `x` + `y`: window-relative point click (get coords from locate).
            `double=true` clicks twice. `button` applies to pixel/x,y clicks.
            """,
            inputSchema: schema([
                "ref": refProp,
                "app": appProp,
                "target": prop("string", "Natural-language description — resolved via AX tree, then OCR, then optional model"),
                "x": prop("number", "Window-relative x in points (with app)"),
                "y": prop("number", "Window-relative y in points (with app)"),
                "button": prop("string", "Mouse button for pixel clicks: left, right, middle"),
                "double": prop("boolean", "Double-click"),
                "maxSide": maxSideProp,
                "model": prop("boolean", cloud ? "Ignored in cloud mode (no local models)" : "Allow local specialist VLM grounding as last resort for target (LFM3-VL-2B via CoreAI)"),
            ])
        ),
        arguments: ClickArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        // Resolve app for policy: explicit arg, else via ref's snapshot.
        var policyApp = args.app
        if policyApp == nil, let ref = args.ref {
            policyApp = await Policy.app(forRef: ref)
        }
        let detail = args.ref ?? args.target ?? "(\(args.x ?? 0),\(args.y ?? 0))"
        return try await audited("click", app: policyApp, agent: agent, detail: detail) {
            try Policy.requireAct("click", app: policyApp, agent: agent)

            if let ref = args.ref {
                let clicks = (args.double == true) ? 2 : 1
                for _ in 0..<clicks {
                    _ = try await Desktop.json(["click", ref], timeout: 15)
                }
                return ok("clicked \(ref)" + (clicks > 1 ? " x\(clicks)" : ""))
            }

            guard let app = args.app else {
                return fail("click needs `ref`, or `app` + (`target` | `x`+`y`)")
            }

            // Resolve target → (windowId, window-relative point).
            let windowId: String
            let rx: Double
            let ry: Double
            var hitLabel = ""
            var hitConf = 0.0
            var shotPath = ""
            if let target = args.target {
                let modelAsked = args.model == true
                let (hit, hints) = try await Locate.find(
                    app: app, target: target,
                    maxSide: args.maxSide ?? 1600, useModel: modelAsked && !cloud
                )
                guard let hit else {
                    var msg = "could not locate \"\(target)\" in \(app) via AX tree or OCR"
                    if modelAsked && cloud {
                        msg += " — model grounding disabled in cloud mode; try `look` and pick coordinates yourself"
                    }
                    if !hints.isEmpty { msg += "\nnear misses:\n- " + hints.joined(separator: "\n- ") }
                    return fail(msg)
                }
                shotPath = hit.shotPath ?? ""
                // AX hit → semantic ref click is strictly better than pixels.
                if hit.via == "ax", let ref = hit.ref {
                    let clicks = (args.double == true) ? 2 : 1
                    for _ in 0..<clicks {
                        _ = try await Desktop.json(["click", ref], timeout: 15)
                    }
                    return ok("clicked \(ref) via locate:ax [\(hit.label)]" +
                              (clicks > 1 ? " x\(clicks)" : ""))
                }
                guard let wid = hit.windowId else {
                    if !shotPath.isEmpty { try? FileManager.default.removeItem(atPath: shotPath) }
                    return fail("locate hit has no window id for \(app) — try snapshot + ref")
                }
                windowId = wid
                rx = hit.x; ry = hit.y
                hitLabel = "\(hit.via): \(hit.label)"
                hitConf = hit.confidence
            } else if let x = args.x, let y = args.y {
                guard let data = try await Desktop.data(["list-windows", "--app", app]) as? [[String: Any]],
                      let win = Capture.pickWindow(data, app: app),
                      let wid = win["id"] as? String,
                      let bounds = win["bounds"] as? [String: Any],
                      (bounds["width"] as? Double ?? 0) > 0 else {
                    return fail("no capturable window for \(app) — use snapshot + ref instead")
                }
                windowId = wid
                rx = x; ry = y
            } else {
                return fail("with `app`, provide `target` or both `x` and `y`")
            }
            defer { if !shotPath.isEmpty { try? FileManager.default.removeItem(atPath: shotPath) } }

            let button = args.button ?? "left"
            let count = (args.double == true) ? 2 : 1
            _ = try await Desktop.json([
                "mouse-click", "--window-id", windowId,
                "--window-xy", "\(Int(rx)),\(Int(ry))",
                "--button", button, "--count", String(count),
            ], timeout: 15)
            var msg = "clicked at window-relative (\(Int(rx)), \(Int(ry)))"
            if !hitLabel.isEmpty { msg += " [\(hitLabel), conf \(hitConf)]" }
            return ok(msg)
        }
    }

    await server.addTool(
        Tool(
            name: "type",
            description: "Type text into an accessibility element by ref. `submit=true` presses Return after (pass `app` to route the key).",
            inputSchema: schema([
                "ref": refProp,
                "text": prop("string", "Text to insert"),
                "submit": prop("boolean", "Press Return after typing"),
                "app": prop("string", "Application name — routes the Return key when submit=true"),
            ], required: ["ref", "text"])
        ),
        arguments: TypeArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        let app = await Policy.app(forRef: args.ref)
        return try await audited("type", app: app, agent: agent, detail: "\(args.ref) ← \(args.text.prefix(120))") {
            try Policy.requireAct("type", app: app, agent: agent)
            _ = try await Desktop.json(["type", args.ref, args.text], timeout: 30)
            if args.submit == true {
                var pressArgs = ["press", "return"]
                if let appName = args.app { pressArgs += ["--app", appName] }
                _ = try? await Desktop.run(pressArgs, timeout: 10, allowFailure: true)
            }
            return ok("typed \(args.text.count) chars into \(args.ref)" + (args.submit == true ? " + Return" : ""))
        }
    }

    await server.addTool(
        Tool(
            name: "press",
            description: "Send a key combo: return, escape, tab, cmd+c, shift+tab, ... Scoped to an app when given. Plain keys reach a backgrounded app's process; cmd/ctrl/opt chords that fire menu shortcuts (e.g. cmd+t) require the app frontmost and will fail — use the menu item's AX ref instead. Destructive combos need force=true.",
            inputSchema: schema([
                "combo": prop("string", "Key combo, e.g. \"return\", \"escape\", \"cmd+c\", \"shift+tab\""),
                "app": appProp,
                "force": prop("boolean", "Required for destructive combos like cmd+q"),
            ], required: ["combo"])
        ),
        arguments: PressArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        return try await audited("press", app: args.app, agent: agent, detail: args.combo) {
            try Policy.requireAct("press", app: args.app, agent: agent)
            try Policy.checkCombo(args.combo, force: args.force ?? false)
            var cmd = ["press", args.combo]
            if let app = args.app { cmd += ["--app", app] }
            if args.force == true { cmd.append("--force") }
            _ = try await Desktop.json(cmd, timeout: 15)
            return ok("pressed \(args.combo)")
        }
    }

    await server.addTool(
        Tool(
            name: "scroll",
            description: "Scroll an accessibility element from snapshot/find.",
            inputSchema: schema([
                "ref": refProp,
                "direction": prop("string", "up, down, left, right (default down)"),
                "amount": prop("integer", "Scroll units (default 3)"),
            ], required: ["ref"])
        ),
        arguments: ScrollArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        let app = await Policy.app(forRef: args.ref)
        return try await audited("scroll", app: app, agent: agent, detail: "\(args.ref) \(args.direction ?? "down")") {
            try Policy.requireAct("scroll", app: app, agent: agent)
            var cmd = ["scroll", args.ref]
            if let direction = args.direction { cmd += ["--direction", direction] }
            if let amount = args.amount { cmd += ["--amount", String(amount)] }
            _ = try await Desktop.json(cmd, timeout: 15)
            return ok("scrolled \(args.ref)")
        }
    }

    await server.addTool(
        Tool(
            name: "set_value",
            description: "Set an element's value directly via the accessibility attribute — instant, no keystrokes. Best for text fields, sliders, pickers.",
            inputSchema: schema([
                "ref": refProp,
                "value": prop("string", "Value to set"),
            ], required: ["ref", "value"])
        ),
        arguments: RefValueArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        let app = await Policy.app(forRef: args.ref)
        return try await audited("set_value", app: app, agent: agent, detail: "\(args.ref) = \(args.value.prefix(120))") {
            try Policy.requireAct("set_value", app: app, agent: agent)
            _ = try await Desktop.json(["set-value", args.ref, args.value], timeout: 15)
            return ok("set \(args.ref) = \(args.value)")
        }
    }

    await server.addTool(
        Tool(
            name: "select",
            description: "Select an option in a list, dropdown or picker by ref.",
            inputSchema: schema([
                "ref": refProp,
                "value": prop("string", "Option to select"),
            ], required: ["ref", "value"])
        ),
        arguments: RefValueArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        let app = await Policy.app(forRef: args.ref)
        return try await audited("select", app: app, agent: agent, detail: "\(args.ref) → \(args.value)") {
            try Policy.requireAct("select", app: app, agent: agent)
            _ = try await Desktop.json(["select", args.ref, args.value], timeout: 15)
            return ok("selected \(args.value) in \(args.ref)")
        }
    }

    await server.addTool(
        Tool(
            name: "toggle",
            description: "Set a checkbox or switch by ref. `state`: \"on\" → check, \"off\" → uncheck (both idempotent — safe to retry), omit → toggle.",
            inputSchema: schema([
                "ref": refProp,
                "state": prop("string", "on | off | omit for toggle"),
            ], required: ["ref"])
        ),
        arguments: ToggleArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        let app = await Policy.app(forRef: args.ref)
        return try await audited("toggle", app: app, agent: agent, detail: "\(args.ref) \(args.state ?? "toggle")") {
            try Policy.requireAct("toggle", app: app, agent: agent)
            let verb: String
            switch args.state {
            case "on": verb = "check"
            case "off": verb = "uncheck"
            default: verb = "toggle"
            }
            _ = try await Desktop.json([verb, args.ref], timeout: 15)
            return ok("\(verb) \(args.ref)")
        }
    }

    await server.addTool(
        Tool(
            name: "right_click",
            description: "Open an element's context menu semantically (headless — no physical right-click).",
            inputSchema: schema(["ref": refProp], required: ["ref"])
        ),
        arguments: RefArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        let app = await Policy.app(forRef: args.ref)
        return try await audited("right_click", app: app, agent: agent, detail: args.ref) {
            try Policy.requireAct("right_click", app: app, agent: agent)
            _ = try await Desktop.json(["right-click", args.ref], timeout: 15)
            return ok("right-clicked \(args.ref)")
        }
    }

    await server.addTool(
        Tool(
            name: "wait",
            description: """
            Wait for UI state instead of polling. Modes (pick one):
            - `ms`: plain sleep
            - `text`: text appears in an app's AX tree
            - `element`: a ref appears
            - `window`: a window title appears
            - `surface`: a popover/sheet/alert/menu surface opens
            - `event`: lifecycle signal (window-opened, app-launched, focus-changed, ...)
            - `screen`: visible pixel change — `app` scopes to its window,
              `display` to a whole screen, neither = primary display.
              `screenTimeout` sets the budget in ms (default 5000, max 30000).
            """,
            inputSchema: schema([
                "ms": prop("integer", "Sleep milliseconds"),
                "text": prop("string", "Wait until this text appears in the AX tree"),
                "app": appProp,
                "element": prop("string", "Wait until this ref appears"),
                "window": prop("string", "Wait for a window with this title"),
                "surface": prop("string", "popover | sheet | alert | menu | any"),
                "event": prop("string", "window-opened | window-closed | app-launched | app-terminated | focus-changed | surface-appeared | surface-dismissed"),
                "menu": prop("boolean", "Wait until a menu surface is open"),
                "menuClosed": prop("boolean", "Wait until the menu surface is dismissed"),
                "notification": prop("boolean", "Wait for a new notification"),
                "predicate": prop("string", "exists | enabled | visible | actionable | value (with element)"),
                "value": prop("string", "Expected value for predicate=value"),
                "windowId": prop("string", "Scope the wait to a window id"),
                "screen": prop("boolean", "Wait until pixels visibly change (app window, display, or primary screen)"),
                "display": prop("integer", "Display index for screen waits (0 = primary)"),
                "screenTimeout": prop("integer", "Screen-wait budget in ms (default 5000, max 30000)"),
            ])
        ),
        arguments: WaitArgs.self
    ) { args, _ in
        // Native pixel-diff wait — no agent-desktop equivalent.
        if args.screen == true {
            let timeoutMs = min(max(args.screenTimeout ?? 5000, 100), 30000)
            guard let diff = await Change.waitForChange(
                app: args.app, windowId: args.windowId, display: args.display,
                timeout: TimeInterval(timeoutMs) / 1000
            ) else {
                return fail("screen wait: nothing capturable in scope (app=\(args.app ?? "-") display=\(args.display ?? 0))")
            }
            if diff.changed {
                var line = String(format: "screen changed (%.1f%% px)", diff.fraction * 100)
                if let r = diff.dirtyRect {
                    line += String(format: " dirty=%.0f,%.0f %.0fx%.0f", r.origin.x, r.origin.y, r.width, r.height)
                }
                return ok(line)
            }
            return fail("screen unchanged after \(timeoutMs)ms")
        }

        var cmd = ["wait"]
        var modeCount = 0
        if let ms = args.ms {
            cmd.append(String(ms))
            modeCount += 1
        }
        if args.text != nil { cmd += ["--text", args.text!]; modeCount += 1 }
        if args.element != nil { cmd += ["--element", args.element!]; modeCount += 1 }
        if args.window != nil { cmd += ["--window", args.window!]; modeCount += 1 }
        if args.surface != nil { cmd += ["--surface", args.surface!]; modeCount += 1 }
        if args.event != nil { cmd += ["--event", args.event!]; modeCount += 1 }
        if args.menu == true { cmd.append("--menu"); modeCount += 1 }
        if args.menuClosed == true { cmd.append("--menu-closed"); modeCount += 1 }
        if args.notification == true { cmd.append("--notification"); modeCount += 1 }
        if args.predicate != nil { cmd += ["--predicate", args.predicate!]; modeCount += 1 }
        if args.value != nil { cmd += ["--value", args.value!]; modeCount += 1 }
        if args.windowId != nil { cmd += ["--window-id", args.windowId!]; modeCount += 1 }
        if modeCount == 0 { return fail("wait needs at least one mode: ms, text, element, window, surface, event, menu, notification, predicate") }
        if args.ms != nil && modeCount > 1 { return fail("ms (sleep) can't combine with other wait modes") }
        _ = try await Desktop.json(cmd, timeout: 120)
        return ok("wait satisfied: \(cmd.dropFirst().joined(separator: " "))")
    }

    await server.addTool(
        Tool(
            name: "drag",
            description: "Drag from one element ref to another. Requires APPLEDIVE_HEADED=1 — physical drag moves the real cursor.",
            inputSchema: schema([
                "fromRef": refProp,
                "toRef": refProp,
            ], required: ["fromRef", "toRef"])
        ),
        arguments: DragArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        try Policy.requireHeaded("drag")
        let fromApp = await Policy.app(forRef: args.fromRef ?? "")
        let toApp = await Policy.app(forRef: args.toRef ?? "")
        let app = fromApp ?? toApp
        return try await audited("drag", app: app, agent: agent, detail: "\(args.fromRef ?? "?") → \(args.toRef ?? "?")") {
            try Policy.requireAct("drag", app: app, agent: agent)
            _ = try await Desktop.json(
                ["drag", "--from", args.fromRef!, "--to", args.toRef!, "--headed"],
                timeout: 20
            )
            return ok("dragged \(args.fromRef!) → \(args.toRef!)")
        }
    }

    // MARK: app / system primitives

    await server.addTool(
        Tool(
            name: "open",
            description: "Open an app (no activate — no focus theft), a URL (open -g, background), or a file path. Exactly one target.",
            inputSchema: schema([
                "app": appProp,
                "url": prop("string", "http(s) URL to open in the default browser, backgrounded"),
                "path": prop("string", "File or folder path to open"),
                "arguments": prop("array", "Command-line arguments for the app"),
            ])
        ),
        arguments: OpenArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        let targets = [args.app, args.url, args.path].compactMap { $0 }.count
        guard targets == 1 else {
            return fail("open needs exactly one of: app, url, path")
        }
        if let url = args.url {
            return try await audited("open", app: nil, agent: agent, detail: "url \(url)") {
                try Policy.requireAct("open", agent: agent)
                _ = try await Desktop.system(["/usr/bin/open", "-g", url], timeout: 15)
                return ok("opened \(url) in background")
            }
        }
        if let path = args.path {
            return try await audited("open", app: nil, agent: agent, detail: "path \(path)") {
                try Policy.requireAct("open", agent: agent)
                _ = try await Desktop.system(["/usr/bin/open", "-g", path], timeout: 15)
                return ok("opened \(path) in background")
            }
        }
        let appName = args.app!
        return try await audited("open", app: appName, agent: agent, detail: "app \(appName)") {
            try Policy.requireAct("open", app: appName, agent: agent)
            var cmd = ["launch", appName]
            if let extra = args.arguments {
                for arg in extra { cmd += ["--arg", arg] }
            }
            _ = try await Desktop.json(cmd, timeout: 45)
            return ok("launched \(appName)")
        }
    }

    await server.addTool(
        Tool(
            name: "decide",
            description: cloud
                ? "Disabled in cloud mode (APPLEDIVE_CLOUD=1) — no local models. Use `look` and answer from the image yourself."
                : "Ask the on-device model a question about what's on screen — private, free typed perception. Use for 'is X visible?', 'what does this dialog say?', 'which tab is active?'.",
            inputSchema: schema([
                "question": prop("string", "Question about the screen"),
                "app": appProp,
                "screen": prop("integer", "Display index (default primary)"),
                "maxSide": maxSideProp,
            ], required: ["question"])
        ),
        arguments: DecideArgs.self
    ) { args, _ in
        if cloud {
            return fail("decide is disabled in cloud mode (APPLEDIVE_CLOUD=1) — no local models. Use `look` and answer from the image yourself.")
        }
        let shot = try await Capture.screenshot(
            app: args.app, screen: args.screen, maxSide: args.maxSide ?? 1600
        )
        defer { try? FileManager.default.removeItem(atPath: shot.path) }
        let scope = args.app.map { "the \($0) window" } ?? "the screen"
        let answer = try await Eyes.ask("\(args.question) (looking at \(scope))", imagePath: shot.path)
        return ok(answer)
    }

    await server.addTool(
        Tool(
            name: "judge",
            description: cloud
                ? "Disabled in cloud mode (APPLEDIVE_CLOUD=1) — no local models. Judge the state yourself from `state`/`look` output."
                : """
            Ask the local decision model (Liquid d1-2B via /v1/systemone)
            typed questions about a state — one forward pass, calibrated
            probabilities, zero generated tokens. Question types served:
            noul (yes/no -> P(yes), optional {"true","false"} criteria),
            choice (named options -> pick + probabilities; ask one noul
            per option for multi-select), score (2-10 ordered levels).
            `state` is text/JSON; `app` attaches that window's screenshot
            as an image — d1-2B is vision-native, so perceptual questions
            ("does the display show X?") verify as reliably as text ones.
            Batch many questions per call — they share one pass. Ask
            concrete perceptual questions; abstract goal-inference
            ("is the task complete?") calibrates poorly. Low confidence
            means escalate, don't guess.
            Requires a running server: APPLEDIVE_D1_URL (default
            http://127.0.0.1:8095), e.g. `llama-server -m d1-2B-Q8_0.gguf
            --mmproj mmproj-d1-2B-Q8_0.gguf -b 8192 -ub 8192`.
            """,
            inputSchema: schema([
                "questions": prop("string", "JSON object of named questions (d1 schema: type, instructions, criteria)"),
                "state": prop("string", "Text or JSON describing the situation (OCR dump, task context, ...)"),
                "app": appProp,
                "maxSide": maxSideProp,
                "abstainBelow": prop("number", "Choice: pick the explicit 'I don't know' option when the best other option's renormalized probability is below this (0-1)"),
                "scoreReadout": prop("string", "Score readout: mean | median | argmax (default median)"),
            ], required: ["questions"])
        ),
        arguments: JudgeArgs.self
    ) { args, _ in
        if cloud {
            return fail("judge is disabled in cloud mode (APPLEDIVE_CLOUD=1) — no local models. Judge the state yourself from `state`/`look` output.")
        }
        guard let qData = args.questions.data(using: .utf8),
              let questions = try? JSONSerialization.jsonObject(with: qData) as? [String: Any] else {
            return fail("questions must be a JSON object, e.g. {\"done\":{\"type\":\"noul\",\"instructions\":\"Is it done?\"}}")
        }
        var body: [String: Any] = ["questions": questions]
        if let state = args.state, !state.isEmpty { body["state"] = state }
        if let app = args.app {
            do {
                let shot = try await Capture.screenshot(
                    app: app, screen: nil, maxSide: args.maxSide ?? 1280
                )
                defer { try? FileManager.default.removeItem(atPath: shot.path) }
                let png = try Data(contentsOf: URL(fileURLWithPath: shot.path))
                body["images"] = ["data:image/png;base64,\(png.base64EncodedString())"]
            } catch {
                return fail("judge: screenshot failed — \(error.localizedDescription)")
            }
        }
        if let ab = args.abstainBelow { body["abstain_below"] = ab }
        if let sr = args.scoreReadout { body["score_readout"] = sr }

        let base = ProcessInfo.processInfo.environment["APPLEDIVE_D1_URL"]
            ?? "http://127.0.0.1:8095"
        var req = URLRequest(url: URL(string: base + "/v1/systemone")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 60

        let started = Date()
        let data: Data
        let http: HTTPURLResponse?
        do {
            let (d, resp) = try await URLSession.shared.data(for: req)
            data = d
            http = resp as? HTTPURLResponse
        } catch {
            return fail("decision model unreachable at \(base) — \(error.localizedDescription). Start it: llama-server -m d1-2B-Q8_0.gguf --mmproj mmproj-d1-2B-Q8_0.gguf -b 8192 -ub 8192")
        }
        // URLSession does not throw on 4xx/5xx — without this check an
        // invalid question or oversized image returns the error JSON as a
        // successful "decision", silently zeroing every probability.
        if let code = http?.statusCode, !(200..<300).contains(code) {
            return fail("decision model HTTP \(code): \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
        let elapsed = Date().timeIntervalSince(started)
        guard let resp = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return fail("decision model returned non-JSON: \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
        let usage = resp["usage"] as? [String: Any] ?? [:]
        let inTok = usage["input_tokens"] as? Int ?? 0
        var out = "decision: \(Int(elapsed * 1000))ms, \(inTok) tokens in, 0 out (single forward pass)\n"
        out += jsonText(resp["answers"] ?? resp)
        return ok(out)
    }

    // MARK: extended read primitives

    await server.addTool(
        Tool(
            name: "inspect",
            description: """
            Read an element's live property or state by ref — cheaper than a fresh
            snapshot when you need one field. Value properties: text, value,
            title, bounds, role, states. State checks: visible, enabled, checked,
            focused, expanded, selected.
            """,
            inputSchema: schema([
                "ref": refProp,
                "property": prop("string", "text (default) | value | title | bounds | role | states | visible | enabled | checked | focused | expanded | selected"),
            ], required: ["ref"])
        ),
        arguments: InspectArgs.self
    ) { args, _ in
        let property = args.property ?? "text"
        let stateProps: Set<String> = ["visible", "enabled", "checked", "focused", "expanded", "selected"]
        let valueProps: Set<String> = ["text", "value", "title", "bounds", "role", "states"]
        guard stateProps.contains(property) || valueProps.contains(property) else {
            return fail("unknown property \(property) — values: text, value, title, bounds, role, states; states: visible, enabled, checked, focused, expanded, selected")
        }
        let cmd = stateProps.contains(property)
            ? ["is", args.ref, "--property", property]
            : ["get", args.ref, "--property", property]
        let data = try await Desktop.data(cmd, timeout: 15)
        return ok(data.map(jsonText) ?? "null")
    }

    await server.addTool(
        Tool(
            name: "displays",
            description: "List connected displays with bounds (points) and scale factor — needed to map screenshot pixels to desktop coordinates on multi-monitor setups.",
            inputSchema: emptySchema()
        ),
        arguments: EmptyArgs.self
    ) { _, _ in
        let data = try await Desktop.data(["list-displays"], timeout: 10)
        return ok(data.map(jsonText) ?? "[]")
    }

    await server.addTool(
        Tool(
            name: "apps",
            description: "List running GUI applications (pid, name, active state). Pass `app` to check whether one is running.",
            inputSchema: schema(["app": appProp])
        ),
        arguments: AppsArgs.self
    ) { args, _ in
        var cmd = ["list-apps"]
        if let app = args.app { cmd += ["--app", app] }
        let data = try await Desktop.data(cmd, timeout: 15)
        return ok(data.map(jsonText) ?? "[]")
    }

    await server.addTool(
        Tool(
            name: "surfaces",
            description: "List an app's live accessibility surfaces — window, menu, sheet, popover, alert. Scope with `app` or `windowId`.",
            inputSchema: schema([
                "app": appProp,
                "windowId": prop("string", "Window id from windows/list-windows"),
            ])
        ),
        arguments: SurfacesArgs.self
    ) { args, _ in
        var cmd = ["list-surfaces"]
        if let app = args.app { cmd += ["--app", app] }
        if let wid = args.windowId { cmd += ["--window-id", wid] }
        let data = try await Desktop.data(cmd, timeout: 15)
        return ok(data.map(jsonText) ?? "[]")
    }

    await server.addTool(
        Tool(
            name: "notifications",
            description: """
            Notification Center. action=list (default, read-only): list notifications,
            filter by `app`/`text`, `limit` caps results. action=dismiss: dismiss
            notification `index` (1-based, from list). action=dismiss_all: clear
            all (optionally one app's). action=press: click action button `name`
            on notification `index`. `expectedApp`/`expectedTitle` verify the
            notification's identity before acting — use them to avoid hitting
            the wrong notification when the list shifts.
            """,
            inputSchema: schema([
                "action": prop("string", "list (default) | dismiss | dismiss_all | press"),
                "index": prop("integer", "1-based notification index (dismiss/press)"),
                "name": prop("string", "Action button name to click (press), e.g. Reply, Open"),
                "app": prop("string", "Filter/scope to this app's notifications"),
                "text": prop("string", "List filter: substring match on notification text"),
                "limit": prop("integer", "Max notifications to return (list)"),
                "expectedApp": prop("string", "Abort unless notification at index is from this app"),
                "expectedTitle": prop("string", "Abort unless notification at index has this title"),
            ])
        ),
        arguments: NotificationsArgs.self
    ) { args, ctx in
        let action = args.action ?? "list"
        let agent = ctx.clientInfo?.name
        switch action {
        case "list":
            var cmd = ["list-notifications"]
            if let app = args.app { cmd += ["--app", app] }
            if let text = args.text { cmd += ["--text", text] }
            if let limit = args.limit { cmd += ["--limit", String(limit)] }
            let data = try await Desktop.data(cmd, timeout: 15)
            return ok(data.map(jsonText) ?? "[]")

        case "dismiss", "dismiss_all", "press":
            return try await audited("notifications.\(action)", app: args.app, agent: agent,
                                     detail: "index=\(args.index ?? 0) name=\(args.name ?? "-")") {
                try Policy.requireAct("notifications", app: args.app, agent: agent)
                var cmd: [String]
                switch action {
                case "dismiss":
                    guard let index = args.index else { return fail("dismiss needs index") }
                    cmd = ["dismiss-notification", String(index)]
                    if let app = args.app { cmd += ["--app", app] }
                case "dismiss_all":
                    cmd = ["dismiss-all-notifications"]
                    if let app = args.app { cmd += ["--app", app] }
                default:
                    guard let index = args.index, let name = args.name else {
                        return fail("press needs index and name (action button)")
                    }
                    cmd = ["notification-action", String(index), name]
                }
                // agent-desktop refuses dismiss/press without an expected-identity
                // field — fall back to `app` so callers don't have to repeat it.
                // dismiss-all takes only --app.
                if action != "dismiss_all" {
                    let expectedApp = args.expectedApp ?? args.app
                    if let expected = expectedApp { cmd += ["--expected-app", expected] }
                    if let expected = args.expectedTitle { cmd += ["--expected-title", expected] }
                    if args.expectedApp == nil && args.expectedTitle == nil && args.app == nil {
                        return fail("\(action) needs expectedApp or expectedTitle — agent-desktop requires an identity check so a shifted list can't hit the wrong notification")
                    }
                }
                let data = try await Desktop.data(cmd, timeout: 15)
                return ok("notification \(action) done\n\(data.map(jsonText) ?? "{}")")
            }

        default:
            return fail("unknown action \(action) — list | dismiss | dismiss_all | press")
        }
    }

    // MARK: extended actuation primitives

    await server.addTool(
        Tool(
            name: "set_expanded",
            description: "Expand or collapse a disclosure triangle / tree item by ref. Idempotent — safe to retry.",
            inputSchema: schema([
                "ref": refProp,
                "expanded": prop("boolean", "true = expand, false = collapse"),
            ], required: ["ref", "expanded"])
        ),
        arguments: SetExpandedArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        let app = await Policy.app(forRef: args.ref)
        let verb = args.expanded ? "expand" : "collapse"
        return try await audited(verb, app: app, agent: agent, detail: args.ref) {
            try Policy.requireAct(verb, app: app, agent: agent)
            _ = try await Desktop.json([verb, args.ref], timeout: 15)
            return ok("\(verb)ed \(args.ref)")
        }
    }

    await server.addTool(
        Tool(
            name: "scroll_to",
            description: "Scroll an element into the visible area by ref — use before clicking something `find` located but that may be off-screen.",
            inputSchema: schema(["ref": refProp], required: ["ref"])
        ),
        arguments: RefArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        let app = await Policy.app(forRef: args.ref)
        return try await audited("scroll_to", app: app, agent: agent, detail: args.ref) {
            try Policy.requireAct("scroll_to", app: app, agent: agent)
            _ = try await Desktop.json(["scroll-to", args.ref], timeout: 15)
            return ok("scrolled \(args.ref) into view")
        }
    }

    await server.addTool(
        Tool(
            name: "focus",
            description: "Set keyboard focus on an element by ref — prepares it for type/press without a click. May raise the window.",
            inputSchema: schema(["ref": refProp], required: ["ref"])
        ),
        arguments: RefArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        let app = await Policy.app(forRef: args.ref)
        return try await audited("focus", app: app, agent: agent, detail: args.ref) {
            try Policy.requireAct("focus", app: app, agent: agent)
            _ = try await Desktop.json(["focus", args.ref], timeout: 15)
            return ok("focused \(args.ref)")
        }
    }

    await server.addTool(
        Tool(
            name: "window",
            description: """
            Window management. action:
            - focus: bring window to front (needs app, windowId, or title)
            - minimize | maximize | restore: window state (needs app or windowId)
            - move: reposition (x, y in points — needs app or windowId)
            - resize: new size (width, height in points — needs app or windowId)
            focus and restore require APPLEDIVE_HEADED=1 (they can raise windows /
            take key focus). For a zoomed window, maximize toggles it back headless.
            """,
            inputSchema: schema([
                "action": prop("string", "focus | minimize | maximize | restore | move | resize"),
                "app": appProp,
                "windowId": prop("string", "Window id from windows"),
                "title": prop("string", "Window title, partial match (focus only)"),
                "x": prop("number", "New X position in points (move)"),
                "y": prop("number", "New Y position in points (move)"),
                "width": prop("number", "New width in points (resize)"),
                "height": prop("number", "New height in points (resize)"),
            ], required: ["action"])
        ),
        arguments: WindowArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        let action = args.action
        let policyApp = args.app
        // agent-desktop denies focus-stealing ops headless: focus-window always,
        // restore when the window is minimized (it raises the window).
        let headedOnly: Set<String> = ["focus", "restore"]
        if headedOnly.contains(action) {
            try Policy.requireHeaded("window \(action)")
        }
        return try await audited("window.\(action)", app: policyApp, agent: agent,
                                 detail: "app=\(args.app ?? "-") wid=\(args.windowId ?? "-")") {
            try Policy.requireAct("window", app: policyApp, agent: agent)
            var cmd: [String]
            switch action {
            case "focus":
                cmd = ["focus-window"]
                if let wid = args.windowId { cmd += ["--window-id", wid] }
                if let app = args.app { cmd += ["--app", app] }
                if let title = args.title { cmd += ["--title", title] }
                guard args.windowId != nil || args.app != nil || args.title != nil else {
                    return fail("window focus needs app, windowId, or title")
                }
            case "minimize", "maximize", "restore":
                guard args.app != nil || args.windowId != nil else {
                    return fail("window \(action) needs app or windowId")
                }
                cmd = [action]
                if let app = args.app { cmd += ["--app", app] }
                if let wid = args.windowId { cmd += ["--window-id", wid] }
            case "move":
                guard args.app != nil || args.windowId != nil else {
                    return fail("window move needs app or windowId")
                }
                guard let x = args.x, let y = args.y else {
                    return fail("window move needs x and y")
                }
                cmd = ["move-window", "--x=\(Int(x))", "--y=\(Int(y))"]
                if let app = args.app { cmd += ["--app", app] }
                if let wid = args.windowId { cmd += ["--window-id", wid] }
            case "resize":
                guard args.app != nil || args.windowId != nil else {
                    return fail("window resize needs app or windowId")
                }
                guard let w = args.width, let h = args.height else {
                    return fail("window resize needs width and height")
                }
                cmd = ["resize-window", "--width=\(Int(w))", "--height=\(Int(h))"]
                if let app = args.app { cmd += ["--app", app] }
                if let wid = args.windowId { cmd += ["--window-id", wid] }
            default:
                return fail("unknown window action \(action) — focus | minimize | maximize | restore | move | resize")
            }
            if headedOnly.contains(action) { cmd.append("--headed") }
            let data = try await Desktop.data(cmd, timeout: 20)
            return ok("window \(action) done\n\(data.map(jsonText) ?? "{}")")
        }
    }

    await server.addTool(
        Tool(
            name: "clipboard",
            description: """
            System clipboard. action=get (read-only): read text (default), auto,
            image, or file-urls; `out` chooses where image content is written.
            action=set: write `text`, `image` (PNG path), or `fileUrl` paths —
            overwrites the user's clipboard. action=clear: empty the clipboard.
            """,
            inputSchema: schema([
                "action": prop("string", "get | set | clear"),
                "text": prop("string", "Text to write (set)"),
                "format": prop("string", "get format: text (default) | auto | image | file-urls"),
                "image": prop("string", "Path to PNG to write (set)"),
                "fileUrl": prop("array", "File paths to write as file references (set)"),
                "out": prop("string", "Where to write image content on get (default: private temp file)"),
            ], required: ["action"])
        ),
        arguments: ClipboardArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        switch args.action {
        case "get":
            var cmd = ["clipboard-get"]
            if let format = args.format { cmd += ["--format", format] }
            if let out = args.out { cmd += ["--out", out] }
            let data = try await Desktop.data(cmd, timeout: 15)
            return ok(data.map(jsonText) ?? "null")

        case "set", "clear":
            let setDetail = args.text.map { "set \(String($0.prefix(80)))" }
                ?? args.image.map { "set image \($0)" }
                ?? args.fileUrl.map { "set \($0.count) file url(s)" }
                ?? "set (empty)"
            return try await audited("clipboard.\(args.action)", app: nil, agent: agent,
                                     detail: args.action == "set" ? setDetail : "clear") {
                try Policy.requireAct("clipboard", agent: agent)
                if args.action == "clear" {
                    _ = try await Desktop.json(["clipboard-clear"], timeout: 10)
                    return ok("clipboard cleared")
                }
                var cmd = ["clipboard-set"]
                if let image = args.image { cmd += ["--image", image] }
                if let urls = args.fileUrl {
                    for url in urls { cmd += ["--file-url", url] }
                }
                if let text = args.text { cmd.append(text) }
                _ = try await Desktop.json(cmd, timeout: 15)
                return ok("clipboard set")
            }

        default:
            return fail("unknown clipboard action \(args.action) — get | set | clear")
        }
    }

    await server.addTool(
        Tool(
            name: "quit",
            description: "Quit an application gracefully (saves state). `force=true` terminates the process instead — can lose unsaved work.",
            inputSchema: schema([
                "app": appProp,
                "windowId": prop("string", "Window id — closes the app instance owning that window when several run"),
                "force": prop("boolean", "Terminate instead of graceful quit (destructive)"),
            ], required: ["app"])
        ),
        arguments: QuitArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        return try await audited("quit", app: args.app, agent: agent,
                                 detail: args.app + (args.force == true ? " (force)" : "")) {
            try Policy.requireAct("quit", app: args.app, agent: agent)
            var cmd = ["close-app", args.app]
            if let wid = args.windowId { cmd += ["--window-id", wid] }
            if args.force == true { cmd.append("--force") }
            let data = try await Desktop.data(cmd, timeout: 30)
            return ok("quit \(args.app)\n\(data.map(jsonText) ?? "{}")")
        }
    }

    await server.addTool(
        Tool(
            name: "system_surface",
            description: "Open a shell surface and return the window it presents. On macOS only `notification-center` opens (Notification Center UI).",
            inputSchema: schema([
                "surface": prop("string", "notification-center (macOS)"),
            ], required: ["surface"])
        ),
        arguments: SystemSurfaceArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        return try await audited("system_surface", app: nil, agent: agent, detail: args.surface) {
            try Policy.requireAct("system_surface", agent: agent)
            let data = try await Desktop.data(["open-system-surface", "--surface", args.surface], timeout: 20)
            return ok("opened \(args.surface)\n\(data.map(jsonText) ?? "{}")")
        }
    }

    await server.addTool(
        Tool(
            name: "batch",
            description: """
            Run a bounded, sequential, non-atomic batch of agent-desktop \
            commands in one call — the multi-action primitive: one turn emits \
            a plan, it executes in order, all results come back together. \
            `commands` is an array of {"command": <name>, "args": {...}} using \
            the same argument names as the agent-desktop CLI (snake_case, e.g. \
            {"command": "click", "args": {"ref_id": "@s1abc:e3"}}). \
            Read-only commands (snapshot/find/get/is/list-*/wait/status/\
            screenshot/clipboard-get/permissions/version/skills) always pass; \
            mutating commands are policy-checked per resolved app — via `app`, \
            `window_id`, or @refs in args — and the WHOLE batch is rejected \
            before anything runs if any entry is denied. stopOnError defaults \
            true. Max 64 entries.
            """,
            inputSchema: schema([
                "commands": prop("array", "Array of {command, args} objects — agent-desktop commands with snake_case args"),
                "stopOnError": prop("boolean", "Halt on first failed command (default true)"),
                "timeoutMs": prop("integer", "Whole-batch wall-clock budget in ms (agent-desktop default 60000)"),
                "force": prop("boolean", "Allow dangerous combos (e.g. cmd+q) inside press entries"),
            ], required: ["commands"])
        ),
        arguments: BatchArgs.self
    ) { args, ctx in
        let agent = ctx.clientInfo?.name
        let names = args.commands.map(\.command).joined(separator: ", ")
        return try await audited("batch", app: nil, agent: agent,
                                 detail: "\(args.commands.count) cmds: \(names)") {
            guard !args.commands.isEmpty else {
                return fail("batch needs at least one command")
            }
            guard args.commands.count <= 64 else {
                return fail("batch is capped at 64 entries (got \(args.commands.count))")
            }

            // Policy pass — before anything executes. Read-only entries pass
            // free; mutating entries resolve their target apps and each must
            // independently satisfy act mode.
            var windowApps: [String: String]? = nil
            for entry in args.commands {
                let cmd = entry.command
                guard cmd != "batch" else {
                    return fail("nested batch is not allowed")
                }
                guard !batchReadOnlyCommands.contains(cmd) else { continue }

                var apps = Set<String>()
                if case .string(let appName)? = entry.args?["app"] {
                    apps.insert(appName)
                }
                if case .string(let wid)? = entry.args?["window_id"], !wid.isEmpty {
                    if windowApps == nil { windowApps = await batchWindowApps() }
                    if let appName = windowApps?[wid] { apps.insert(appName) }
                }
                var refs = Set<String>()
                for v in (entry.args ?? [:]).values { batchRefs(v, into: &refs) }
                for ref in refs {
                    if let appName = await Policy.app(forRef: ref) {
                        apps.insert(appName)
                    }
                }

                if apps.isEmpty {
                    try Policy.requireAct("batch:\(cmd)", agent: agent)
                } else {
                    for appName in apps {
                        try Policy.requireAct("batch:\(cmd)", app: appName, agent: agent)
                    }
                }
                if cmd == "press", case .string(let combo)? = entry.args?["combo"] {
                    try Policy.checkCombo(combo, force: args.force ?? false)
                }
            }

            let payload: [[String: Any]] = args.commands.map { entry in
                ["command": entry.command,
                 "args": (entry.args ?? [:]).mapValues(\.any)]
            }
            let jsonData = try JSONSerialization.data(withJSONObject: payload)
            var cmdArgs = ["batch", String(decoding: jsonData, as: UTF8.self)]
            if args.stopOnError != false { cmdArgs.append("--stop-on-error") }
            if let t = args.timeoutMs { cmdArgs += ["--timeout-ms", String(t)] }
            let spawnTimeout = TimeInterval(args.timeoutMs ?? 60_000) / 1000 + 20
            let envelope = try await Desktop.json(cmdArgs, timeout: spawnTimeout)

            // Record snapshot→app mappings minted inside the batch so refs
            // resolve for policy in later calls (same as snapshot/find do).
            if let results = (envelope["data"] as? [String: Any])?["results"]
                    as? [[String: Any]] {
                for r in results {
                    guard let i = r["index"] as? Int, i < args.commands.count,
                          let data = r["data"] as? [String: Any],
                          let sid = data["snapshot_id"] as? String else { continue }
                    var appName = data["app"] as? String
                    if appName == nil,
                       case .string(let s)? = args.commands[i].args?["app"] {
                        appName = s
                    }
                    if let appName {
                        await Policy.RefIndex.shared.record(snapshotId: sid, app: appName)
                    }
                }
            }
            return ok(jsonText(envelope["data"] ?? envelope))
        }
    }

    await server.addTool(
        Tool(
            name: "listen",
            description: "Listen on the microphone and return the transcript (on-device speech recognition). Blocks until you stop talking (silence endpointing) or timeoutMs hits. Use for voice input from the user. Requires the host app to declare speech-recognition and microphone usage descriptions — if it doesn't, this fails with an error naming the host and the missing key.",
            inputSchema: schema([
                "timeoutMs": prop("integer", "Max listen time in ms (default 15000, max 60000)"),
                "silenceMs": prop("integer", "End the utterance after this much silence in ms (default 1200)"),
                "language": prop("string", "BCP-47 locale e.g. \"en-US\" (default: system)"),
            ])
        ),
        arguments: ListenArgs.self
    ) { args, _ in
        let timeout = TimeInterval(min(max(args.timeoutMs ?? 15_000, 1_000), 60_000)) / 1000
        let silence = TimeInterval(min(max(args.silenceMs ?? 1_200, 300), 10_000)) / 1000
        let locale = args.language.map { Locale(identifier: $0) }
        do {
            let text = try await Voice.listen(timeout: timeout,
                                              silence: silence,
                                              locale: locale)
            return ok(text.isEmpty ? "(silence — nothing heard)" : text)
        } catch {
            return fail(error.localizedDescription)
        }
    }

    await server.addTool(
        Tool(
            name: "speak",
            description: "Speak text aloud via the system voice (on-device TTS, `/usr/bin/say`). Blocks until finished. Optional `voice` picks a system voice name (e.g. \"Samantha\", \"Alex\", \"Daniel\").",
            inputSchema: schema([
                "text": prop("string", "Text to speak"),
                "rate": prop("number", "Speech rate 0.0–1.0 (default ≈0.5)"),
                "voice": prop("string", "System voice name, e.g. \"Samantha\" or \"Alex\" (default: system)"),
            ], required: ["text"])
        ),
        arguments: SpeakArgs.self
    ) { args, _ in
        do {
            try await Voice.speak(args.text, voice: args.voice,
                                  rate: args.rate)
            return ok("spoke \(args.text.count) chars")
        } catch {
            return fail(error.localizedDescription)
        }
    }

    await server.addTool(
        Tool(
            name: "policy",
            description: "Show the effective consent policy: mode, per-app and per-agent rules, headed flag, audit log. Pass `app` to see the effective mode for that app.",
            inputSchema: schema(["app": appProp])
        ),
        arguments: PolicyArgs.self
    ) { args, ctx in
        let cfg = Policy.loadConfig()
        let effective = Policy.mode(forApp: args.app, agent: ctx.clientInfo?.name)
        return ok("""
        global mode: \(Policy.globalMode.rawValue)
        headed enabled: \(Policy.headedEnabled)
        \(args.app.map { "effective mode for \($0): \(effective.rawValue)" } ?? "")
        allowApps: \(cfg.allowApps?.joined(separator: ", ") ?? "* (all)")
        denyApps: \(cfg.denyApps?.joined(separator: ", ") ?? "-")
        readonlyApps: \(cfg.readonlyApps?.joined(separator: ", ") ?? "-")
        dangerous combos (need force=true): \(Policy.dangerousCombos.sorted().joined(separator: ", "))
        config file: \(Policy.configURL.path)
        """)
    }
}
