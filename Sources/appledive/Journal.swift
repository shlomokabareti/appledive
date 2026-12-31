import Foundation

/// Action journal — remembers what was tried and what happened, so repeated
/// identical actions can be flagged instead of looping forever.
///
/// This is the appledive-side fix for the failure mode every mined repo hit
/// independently: an agent clicking the same toggle until the task times out.
/// The journal never blocks — it annotates results with a streak warning so
/// the *client* decides (Skyline's doubtful/repeats pattern).
actor Journal {
    static let shared = Journal()

    struct Entry: Sendable {
        var tool: String
        var app: String?
        var signature: String
        var outcome: String
        var changed: Bool?
        var at: Date
    }

    private var entries: [Entry] = []
    private let limit = 200
    /// Identical signatures closer than this count as a streak.
    private let streakWindow: TimeInterval = 20

    /// Record an action. Returns the consecutive-identical streak length
    /// (including this entry) when it meets `warnAt`, else 0.
    @discardableResult
    func note(tool: String, app: String?, signature: String, outcome: String, changed: Bool?) -> Int {
        entries.append(Entry(tool: tool, app: app, signature: signature,
                             outcome: outcome, changed: changed, at: Date()))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        return streak(signature: signature)
    }

    /// Consecutive identical signatures walking backwards from newest,
    /// within `streakWindow`.
    func streak(signature: String) -> Int {
        let cutoff = Date().addingTimeInterval(-streakWindow)
        var count = 0
        for entry in entries.reversed() {
            guard entry.at > cutoff else { break }
            guard entry.signature == signature else { break }
            count += 1
        }
        return count
    }

    /// Recent entries for debugging/inspection.
    func recent(_ n: Int = 20) -> [Entry] {
        Array(entries.suffix(n))
    }
}
