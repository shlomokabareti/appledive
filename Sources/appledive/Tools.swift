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

// MARK: - Argument types

private struct EmptyArgs: Decodable, Sendable {}

private struct LookArgs: Decodable, Sendable {
    var app: String?
    var screen: Int?
    var question: String?
}

private struct SnapshotArgs: Decodable, Sendable {
    var app: String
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

private struct ClickArgs: Decodable, Sendable {
    var ref: String?
    var app: String?
    var target: String?
    var button: String?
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

private struct OpenArgs: Decodable, Sendable {
    var app: String
    var arguments: [String]?
}

private struct DecideArgs: Decodable, Sendable {
    var question: String
    var app: String?
    var screen: Int?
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

private func emptySchema() -> Value {
    schema([:])
}

// MARK: - Registration

func registerTools(on server: Server) async {
    await server.addTool(
        Tool(
            name: "status",
            description: "Health check: agent-desktop permissions/session plus on-device model (fm) availability and the current policy mode.",
            inputSchema: emptySchema()
        ),
        arguments: EmptyArgs.self
    ) { _, _ in
        let ad = try await Desktop.json(["status"], timeout: 10)
        let adData = ad["data"] ?? ad
        let fmReason = await Eyes.isAvailable() ? "available" : await Eyes.unavailableReason()
        return ok("""
        agent-desktop: \(jsonText(adData))

        eyes (Apple fm / Foundation Models): \(fmReason)
        mode: \(Policy.mode.rawValue)
        """)
    }

    await server.addTool(
        Tool(
            name: "windows",
            description: "List visible application windows with ids, titles, bounds (points) and focus state. Use the id with window-scoped actions.",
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
            description: "Screenshot the screen or one app's window and return it as an image. Optionally pass `question` to get an on-device (private, free) answer about what is shown.",
            inputSchema: schema([
                "app": prop("string", "Application name to capture (e.g. \"Safari\"). Omit for full screen."),
                "screen": prop("integer", "Display index from list-displays (0 = primary). Ignored when app is set."),
                "question": prop("string", "Optional question about the screenshot, answered on-device."),
            ])
        ),
        arguments: LookArgs.self
    ) { args, _ in
        let shot = try await Capture.screenshot(app: args.app, screen: args.screen)
        defer { try? FileManager.default.removeItem(atPath: shot.path) }

        guard let png = try? Data(contentsOf: URL(fileURLWithPath: shot.path)) else {
            return fail("screenshot file unreadable: \(shot.path)")
        }

        var notes: [String] = []
        if let app = args.app {
            notes.append("window: \(shot.windowTitle ?? app) (\(shot.windowId ?? "no-id"))")
        } else {
            notes.append("full display capture")
        }

        var content: [Tool.Content] = [
            .image(png, mimeType: "image/png"),
            .text(notes.joined(separator: "\n")),
        ]

        if let question = args.question {
            do {
                let answer = try await Eyes.ask(question, imagePath: shot.path)
                content.append(.text("on-device answer: \(answer)"))
            } catch {
                content.append(.text("on-device answer unavailable: \(error.localizedDescription)"))
            }
        } else if !(await Eyes.isAvailable()) {
            content.append(.text("note: on-device eyes offline — \(await Eyes.unavailableReason())"))
        }
        return CallTool.Result(content: content)
    }

    await server.addTool(
        Tool(
            name: "snapshot",
            description: "Accessibility tree of an app's window with @ref ids (@sXXXX:eN). Use refs with click/type/scroll — much cheaper and more reliable than pixels.",
            inputSchema: schema(["app": prop("string", "Application name (e.g. \"Safari\")")], required: ["app"])
        ),
        arguments: SnapshotArgs.self
    ) { args, _ in
        let data = try await Desktop.data(["snapshot", "-i", "--app", args.app], timeout: 45)
        return ok(data.map(jsonText) ?? #"{"error":"empty response"}"#)
    }

    await server.addTool(
        Tool(
            name: "find",
            description: "Search an app's accessibility tree by role, name, text or value. Returns matching elements with refs.",
            inputSchema: schema([
                "app": prop("string", "Application name"),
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
        return ok(data.map(jsonText) ?? "[]")
    }

    await server.addTool(
        Tool(
            name: "click",
            description: """
            Click something. Two paths:
            - `ref`: click an accessibility element from snapshot/find (preferred — headless, no focus theft).
            - `app` + `target`: describe the target in words (e.g. "the blue Sign in button"); appledive screenshots the window, grounds the description on-device via Apple Foundation Models, and clicks the pixel — for canvas/Electron apps with sparse AX trees.
            """,
            inputSchema: schema([
                "ref": prop("string", "Qualified ref like @s1abc:e12"),
                "app": prop("string", "Application name (required with target)"),
                "target": prop("string", "Natural-language description of what to click (required with app)"),
                "button": prop("string", "Mouse button for pixel clicks: left, right, middle (default left)"),
            ])
        ),
        arguments: ClickArgs.self
    ) { args, _ in
        try Policy.requireAct("click")

        if let ref = args.ref {
            _ = try await Desktop.json(["click", ref], timeout: 15)
            return ok("clicked \(ref)")
        }

        guard let app = args.app, let target = args.target else {
            return fail("click needs either `ref` or both `app` and `target`")
        }

        let shot = try await Capture.screenshot(app: app, screen: nil)
        defer { try? FileManager.default.removeItem(atPath: shot.path) }

        guard let windowId = shot.windowId else {
            return fail("no capturable window found for \(app) — take a snapshot and click by ref instead")
        }
        guard shot.windowWidth > 0 else {
            return fail("window bounds unknown for \(app)")
        }

        guard let hit = try await Eyes.ground(target, in: shot.path) else {
            return fail("on-device model could not locate \"\(target)\" in the \(app) window")
        }
        let (rx, ry) = Capture.windowRelativePoint(x: Double(hit.x), y: Double(hit.y), in: shot)
        let button = args.button ?? "left"
        _ = try await Desktop.json([
            "mouse-click", "--window-id", windowId,
            "--window-xy", "\(Int(rx)),\(Int(ry))",
            "--button", button,
        ], timeout: 15)
        return ok("clicked \"\(target)\" at window-relative (\(Int(rx)), \(Int(ry))) px-conf \(hit.confidence)")
    }

    await server.addTool(
        Tool(
            name: "type",
            description: "Type text into an accessibility element by ref (from snapshot/find). Set submit=true to press Return afterwards (pass app so the key reaches the right process).",
            inputSchema: schema([
                "ref": prop("string", "Qualified ref like @s1abc:e12"),
                "text": prop("string", "Text to insert"),
                "submit": prop("boolean", "Press Return after typing"),
                "app": prop("string", "Application name — used to route the Return key when submit=true"),
            ], required: ["ref", "text"])
        ),
        arguments: TypeArgs.self
    ) { args, _ in
        try Policy.requireAct("type")
        _ = try await Desktop.json(["type", args.ref, args.text], timeout: 30)
        if args.submit == true {
            var pressArgs = ["press", "return"]
            if let app = args.app { pressArgs += ["--app", app] }
            _ = try? await Desktop.run(pressArgs, timeout: 10, allowFailure: true)
        }
        return ok("typed \(args.text.count) chars into \(args.ref)" + (args.submit == true ? " + Return" : ""))
    }

    await server.addTool(
        Tool(
            name: "press",
            description: "Send a key combo: return, escape, tab, cmd+c, shift+tab, ... Optionally scoped to an app (keys go to its process without focusing it). Dangerous combos (cmd+q etc.) require force=true.",
            inputSchema: schema([
                "combo": prop("string", "Key combo, e.g. \"return\", \"escape\", \"cmd+c\", \"shift+tab\""),
                "app": prop("string", "Application name to receive the keys"),
                "force": prop("boolean", "Required for destructive combos like cmd+q"),
            ], required: ["combo"])
        ),
        arguments: PressArgs.self
    ) { args, _ in
        try Policy.requireAct("press")
        try Policy.checkCombo(args.combo, force: args.force ?? false)
        var cmd = ["press", args.combo]
        if let app = args.app { cmd += ["--app", app] }
        if args.force == true { cmd.append("--force") }
        _ = try await Desktop.json(cmd, timeout: 15)
        return ok("pressed \(args.combo)")
    }

    await server.addTool(
        Tool(
            name: "scroll",
            description: "Scroll an accessibility element from snapshot/find.",
            inputSchema: schema([
                "ref": prop("string", "Qualified ref like @s1abc:e12"),
                "direction": prop("string", "up, down, left, right (default down)"),
                "amount": prop("integer", "Scroll units (default 3)"),
            ], required: ["ref"])
        ),
        arguments: ScrollArgs.self
    ) { args, _ in
        try Policy.requireAct("scroll")
        var cmd = ["scroll", args.ref]
        if let direction = args.direction { cmd += ["--direction", direction] }
        if let amount = args.amount { cmd += ["--amount", String(amount)] }
        _ = try await Desktop.json(cmd, timeout: 15)
        return ok("scrolled \(args.ref)")
    }

    await server.addTool(
        Tool(
            name: "open",
            description: "Launch an application WITHOUT activating it — no focus theft, Shlomo keeps his keyboard and mouse. Optionally pass command-line arguments.",
            inputSchema: schema([
                "app": prop("string", "Application name or path"),
                "arguments": prop("array", "Command-line arguments for the app"),
            ], required: ["app"])
        ),
        arguments: OpenArgs.self
    ) { args, _ in
        try Policy.requireAct("open")
        var cmd = ["launch", args.app]
        if let extra = args.arguments {
            for arg in extra { cmd += ["--arg", arg] }
        }
        _ = try await Desktop.json(cmd, timeout: 45)
        return ok("launched \(args.app)")
    }

    await server.addTool(
        Tool(
            name: "decide",
            description: "Ask the on-device model a question about what's on screen — cheap typed perception that never leaves the Mac and costs nothing. Use for 'is X visible?', 'what does this dialog say?', 'which tab is active?'.",
            inputSchema: schema([
                "question": prop("string", "Question about the screen"),
                "app": prop("string", "Limit to one app's window"),
                "screen": prop("integer", "Display index (default primary)"),
            ], required: ["question"])
        ),
        arguments: DecideArgs.self
    ) { args, _ in
        let shot = try await Capture.screenshot(app: args.app, screen: args.screen)
        defer { try? FileManager.default.removeItem(atPath: shot.path) }
        let scope = args.app.map { "the \($0) window" } ?? "the screen"
        let answer = try await Eyes.ask("\(args.question) (looking at \(scope))", imagePath: shot.path)
        return ok(answer)
    }
}
