import Foundation

enum Policy {

    enum Mode: String, Sendable {
        case act
        case readonly
    }

    /// `APPLEDIVE_MODE=readonly` turns every mutating tool into a no-op error.
    /// This is the v0 consent gate — per-app/per-agent policy lands later.
    static var mode: Mode {
        ProcessInfo.processInfo.environment["APPLEDIVE_MODE"] == "readonly" ? .readonly : .act
    }

    static func requireAct(_ tool: String) throws {
        guard mode == .act else {
            throw PolicyError.readonly("appledive is in readonly mode (APPLEDIVE_MODE=readonly); \(tool) is disabled")
        }
    }

    /// Combos that can destroy state or kill apps outright. `press` requires
    /// `force: true` for these — everything else passes through.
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
}

enum PolicyError: Error, LocalizedError {
    case readonly(String)
    case dangerous(String)

    var errorDescription: String? { description }

    var description: String {
        switch self {
        case .readonly(let m): return m
        case .dangerous(let m): return m
        }
    }
}
