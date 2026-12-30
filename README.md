# appledive

A local screen + input layer for CLI agents, exposed as an MCP server.

Your voice → your STT (e.g. Super Whisper) → your CLI agent (Devin, Claude Code,
Codex, Grok, Antigravity) → **appledive** → your Mac.

- **Eyes** — Apple Foundation Models via the `fm` CLI: on-device vision,
  grounding, and screen Q&A. Private, free, Neural-Engine-adjacent.
- **Hands** — [agent-desktop](https://github.com/vercel-labs/agent-desktop):
  headless accessibility actions. Never moves your cursor, steals focus, or
  types into your active window.

The agent stays the brain. appledive is only the eyes and hands — the cheap
perception and actuation layer that would otherwise burn premium-model tokens.

```
┌──────────┐   ┌────────────┐   ┌───────────┐   ┌──────────────┐   ┌─────┐
│  voice   │──▶│  STT (SW)  │──▶│ CLI agent │──▶│  appledive   │──▶│ macOS│
│          │   │  local     │   │ premium   │   │  MCP stdio   │   │ AX/ │
└──────────┘   └────────────┘   └───────────┘   │  eyes: fm    │   │ pixels│
                                               │  hands: ad   │   └─────┘
                                               └──────────────┘
```

## Requirements

| Requirement | Version | Why |
|---|---|---|
| Machine | Apple Silicon Mac | Foundation Models + agent-desktop are arm64/macOS only |
| macOS | **27+** for full features; 26+ for AX/screenshot tools | `fm` ships with macOS 27 |
| Swift toolchain | 6.2+ (Command Line Tools is enough — no Xcode needed) | `swift build` |
| agent-desktop | latest (`brew install agent-desktop`) | hands |
| Apple Intelligence | enabled in System Settings | eyes |

## One-time setup (the human steps)

These need your admin rights — an agent can't do them for you.

```bash
# 1. Install agent-desktop
brew install agent-desktop

# 2. Accept the Foundation Models CLI license (eyes)
sudo fm license

# 3. Grant permissions when prompted (or manually in
#    System Settings → Privacy & Security):
#    - Accessibility        → for agent-desktop
#    - Screen Recording     → for agent-desktop (screenshots)
#    - Apple Intelligence   → System Settings → Apple Intelligence & Siri
```

Verify agent-desktop is healthy:

```bash
agent-desktop status
# expect: "accessibility": {"state":"granted"}, "screen_recording": {"state":"granted"}
```

Verify the on-device model:

```bash
fm --version        # should print a version, not the license nag
fm respond "say ok" # first real inference may take a few seconds
```

## Build

```bash
git clone https://github.com/shlomokabareti/appledive.git
cd appledive
swift build -c release
# binary: .build/release/appledive
```

No Xcode required — the Swift Package Manager + Command Line Tools are enough.

## Wire it into your agents

appledive speaks MCP over stdio. Point any MCP client at the binary.

**Claude Code**

```bash
claude mcp add appledive -- /absolute/path/to/appledive/.build/release/appledive
```

**Codex** — add to `~/.codex/config.toml`:

```toml
[mcp_servers.appledive]
command = "/absolute/path/to/appledive/.build/release/appledive"
```

**Cursor** — `~/.cursor/mcp.json`:

```json
{
  "mcpServers": {
    "appledive": {
      "command": "/absolute/path/to/appledive/.build/release/appledive"
    }
  }
}
```

**Devin / generic stdio MCP** — same shape: `command` = path to the binary,
no args, stdio transport.

## Tools

| Tool | What it does |
|---|---|
| `status` | agent-desktop permissions + fm availability + policy mode |
| `windows` | List windows: ids, titles, bounds, focus |
| `look` | Screenshot (app window or full display) → image + optional on-device answer to `question` |
| `snapshot` | Accessibility tree with `@ref` ids — the cheap path |
| `find` | Search the AX tree by role/name/text/value |
| `click` | By `ref` (preferred) **or** by `app`+`target` description → on-device grounding → pixel click |
| `type` | Text into a `ref`; `submit=true` presses Return |
| `press` | Key combos (`return`, `cmd+c`, `shift+tab`); dangerous combos need `force=true` |
| `scroll` | Scroll an element by ref |
| `open` | Launch an app **without activating it** — no focus theft |
| `decide` | Ask the on-device model a question about the screen — private, free |

## How pixel grounding works

For canvas/Electron apps with sparse AX trees, `click` with `app`+`target`:

1. `agent-desktop screenshot --app X` → PNG of the window
2. `fm respond` with the target description + image → `{x, y, confidence}` in pixels
3. Pixel → window-relative points via actual geometry (pixel width ÷ window
   bounds width = scale factor; no Retina assumptions)
4. `agent-desktop mouse-click --window-id w-N --window-xy x,y` — headless,
   doesn't raise the window or move the pointer

## Policy & safety

- **Headless always.** appledive never passes `--headed` to agent-desktop.
  Shlomo keeps his keyboard, mouse, cursor, and focus.
- `APPLEDIVE_MODE=readonly` disables every mutating tool.
- Destructive key combos (`cmd+q`, `cmd+shift+q`, empty-trash chords) require
  `force=true`.
- All agent-desktop calls run under the `appledive` session namespace.
- Consent is env-level in v0. Per-app allowlists and MCP elicitation are the
  roadmap — see below.

Env vars:

| Var | Default | Meaning |
|---|---|---|
| `APPLEDIVE_MODE` | `act` | `readonly` disables click/type/press/scroll/open |
| `APPLEDIVE_AD_BIN` | auto-detect | Override agent-desktop binary path |

## Development

```bash
swift build              # debug
swift build -c release   # release
```

Smoke test over stdio (JSON-RPC, newline-delimited):

```bash
{ printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}'; \
  sleep 0.3; \
  printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'; \
  printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'; \
  sleep 1; } | .build/debug/appledive
```

## Roadmap

- **Native FoundationModels** — the CLT SDK (26.5) predates macOS 27's image
  prompt API. When the toolchain ships it, `Eyes` swaps `fm` subprocess for
  `LanguageModelSession` + `@Generable` structured output behind the same
  interface.
- **Native AX + ScreenCaptureKit** — drop the agent-desktop dependency once
  the semantics are proven.
- **Consent layer** — per-app allowlists, per-agent permissions (read-only vs
  act), MCP elicitation for risky steps, live "who's connected" surface.
- **Screenshot downscale** — retina PNGs are ~2 MB base64; offer a scaled
  variant for token-friendly `look`.

## License

MIT
