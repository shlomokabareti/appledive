import Foundation
import MCP

// appledive — local screen + input layer for CLI agents.
//
// MCP server over stdio. Eyes: Apple Foundation Models via `fm` (on-device,
// free). Hands: agent-desktop CLI (headless AX actions, no focus theft).
// stdout is the protocol channel — all diagnostics go to stderr.

func log(_ message: String) {
    FileHandle.standardError.write(Data("[appledive] \(message)\n".utf8))
}

let server = Server(
    name: "appledive",
    version: "0.1.0",
    instructions: """
    Local macOS computer-use layer. See the screen (look/snapshot/find), \
    act on it (click/type/press/scroll/open), all headless — never moves the \
    user's cursor, focus, or keyboard. Prefer accessibility refs from \
    snapshot/find over pixel clicks. On-device model handles visual grounding \
    and screen questions privately and for free.
    """
)

await registerTools(on: server)

log("serving on stdio (mode=\(Policy.globalMode.rawValue))")

do {
    try await server.start(transport: StdioTransport())
    try await server.waitUntilFinished()
} catch {
    log("server failed: \(error.localizedDescription)")
    exit(1)
}
await Eyes.shutdown()
await Grounder.shutdown()
