import Foundation

/// Consent + audit policy, v1.
///
/// Config file: ~/.config/appledive/policy.json (all fields optional):
/// {
///   "mode": "act" | "readonly",
///   "allowApps": ["Safari", ...],      // if set, ONLY these apps may be acted on
///   "denyApps":  ["1Password", ...],  // never act here (wins over allowApps)
///   "readonlyApps": ["Mail", ...],    // look/snapshot ok, mutations denied
///   "auditLog": "~/.local/state/appledive/audit.jsonl" | false
/// }
///
/// Env overrides: APPLEDIVE_MODE=readonly forces global readonly;
/// APPLEDIVE_HEADED=1 enables headed-only primitives (drag, physical clicks).
enum Policy {

    // MARK: - Config

    struct Config: Decodable, Sendable {
        var mode: String?
        var allowApps: [String]?
        var denyApps: [String]?
        var readonlyApps: [String]?
        var auditLog: JSONValue?
    }

    /// auditLog accepts a string path, false, or null/absent (default path).
    enum JSONValue: Decodable, Sendable {
        case string(String)
        case bool(Bool)
        case null

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { self = .null; return }
            if let b = try? c.decode(Bool.self) { self = .bool(b); return }
            self = .string(try c.decode(String.self))
        }
    }

    static var configURL: URL {
        URL(fileURLWithPath: NSHomeDirectory() + "/.config/appledive/policy.json")
    }

    static func loadConfig() -> Config {
        guard let data = try? Data(contentsOf: configURL),
              let cfg = try? JSONDecoder().decode(Config.self, from: data) else {
            return Config()
        }
        return cfg
    }

    // MARK: - Mode

    enum Mode: String, Sendable {
        case act
        case readonly
    }

    static var globalMode: Mode {
        if let env = ProcessInfo.processInfo.environment["APPLEDIVE_MODE"] {
            return env == "readonly" ? .readonly : .act
        }
        return loadConfig().mode == "readonly" ? .readonly : .act
    }

    static var headedEnabled: Bool {
        ProcessInfo.processInfo.environment["APPLEDIVE_HEADED"] == "1"
    }

    /// Effective mode for actions targeting `app` (nil = unknown app).
    /// Fail-closed: when allowApps is configured, unknown apps are readonly.
    static func mode(forApp app: String?) -> Mode {
        if globalMode == .readonly { return .readonly }
        let cfg = loadConfig()
        if let app {
            let lowered = app.lowercased()
            if cfg.denyApps?.contains(where: { $0.lowercased() == lowered }) == true {
                return .readonly
            }
            if cfg.readonlyApps?.contains(where: { $0.lowercased() == lowered }) == true {
                return .readonly
            }
        }
        if let allow = cfg.allowApps {
            guard let app,
                  allow.contains(where: { $0.lowercased() == app.lowercased() }) else {
                return .readonly
            }
        }
        return .act
    }

    static func requireAct(_ tool: String, app: String? = nil) throws {
        guard mode(forApp: app) == .act else {
            let scope = app.map { " in \($0)" } ?? ""
            throw PolicyError.readonly(
                "appledive policy denies \(tool)\(scope) (mode=\(mode(forApp: app).rawValue)). " +
                "Adjust ~/.config/appledive/policy.json or APPLEDIVE_MODE."
            )
        }
    }

    static func requireHeaded(_ tool: String) throws {
        guard headedEnabled else {
            throw PolicyError.headedRequired(
                "\(tool) needs physical input (agent-desktop --headed), which can move the user's " +
                "cursor and focus. Set APPLEDIVE_HEADED=1 to enable it explicitly."
            )
        }
    }

    /// Combos that can destroy state or kill apps outright.
    static let dangerousCombos: Set<String> = [
        "cmd+q", "cmd+shift+q", "cmd+ctrl+q", "cmd+option+escape",
        "cmd+shift+delete", "cmd+option+backspace",
    ]

    static func checkCombo(_ combo: String, force: Bool) throws {
        let normalized = combo.lowercased().replacingOccurrences(of: " ", with: "")
        if dangerousCombos.contains(normalized) && !force {
            throw PolicyError.dangerous("refusing to send \(combo) without force=true")
        }
    }

    // MARK: - Ref → app resolution

    /// Snapshot ids look like `s1whjntxbj06qn`; refs are `@<snapshot>:eN`.
    /// The snapshot tool records app per snapshot id so ref-scoped actions can
    /// still be checked against per-app policy.
    actor RefIndex {
        static let shared = RefIndex()
        private var apps: [String: String] = [:]
        private var order: [String] = []
        private let limit = 200

        func record(snapshotId: String, app: String) {
            if apps[snapshotId] == nil { order.append(snapshotId) }
            apps[snapshotId] = app
            while order.count > limit {
                apps[order.removeFirst()] = nil
            }
        }

        static func snapshotId(ofRef ref: String) -> String? {
            guard ref.hasPrefix("@") else { return nil }
            let body = ref.dropFirst()
            guard let colon = body.firstIndex(of: ":") else { return nil }
            return String(body[..<colon])
        }

        func app(forRef ref: String) -> String? {
            guard let sid = Self.snapshotId(ofRef: ref) else { return nil }
            return apps[sid]
        }
    }

    /// Resolve the app a ref belongs to (via recorded snapshots), for policy.
    static func app(forRef ref: String) async -> String? {
        await RefIndex.shared.app(forRef: ref)
    }

    // MARK: - Audit log

    /// Append one JSONL record per mutating tool call.
    /// `agent` is the MCP client name from the initialize handshake
    /// (e.g. "devin", "claude-code") when known.
    static func audit(tool: String, app: String?, agent: String? = nil, detail: String, outcome: String) {
        let cfg = loadConfig()
        let path: String?
        switch cfg.auditLog {
        case .none, .null: path = NSHomeDirectory() + "/.local/state/appledive/audit.jsonl"
        case .bool(false): return
        case .bool(true), .string?:
            if case .string(let p)? = cfg.auditLog {
                path = (p as NSString).expandingTildeInPath
            } else {
                path = NSHomeDirectory() + "/.local/state/appledive/audit.jsonl"
            }
        }
        guard let path else { return }
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let record: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "tool": tool,
            "app": app ?? NSNull(),
            "agent": agent ?? NSNull(),
            "detail": String(detail.prefix(300)),
            "outcome": outcome,
        ]
        guard let line = try? JSONSerialization.data(withJSONObject: record),
              var text = String(data: line, encoding: .utf8) else { return }
        text += "\n"
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path)) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        }
    }
}

enum PolicyError: Error, LocalizedError {
    case readonly(String)
    case dangerous(String)
    case headedRequired(String)

    var errorDescription: String? { description }

    var description: String {
        switch self {
        case .readonly(let m): return m
        case .dangerous(let m): return m
        case .headedRequired(let m): return m
        }
    }
}
