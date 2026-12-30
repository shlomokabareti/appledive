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

**Perception**

| Tool | What it does |
|---|---|
| `status` | agent-desktop permissions + fm model + policy + audit path |
| `windows` | List windows: ids, titles, bounds, focus |
| `look` | Screenshot → image + optional on-device answer (`question`). Downscaled to `maxSide` px (default 1600) |
| `snapshot` | Accessibility tree with `@ref` ids — the cheap path |
| `find` | Search the AX tree by role/name/text/value |
| `locate` | Ground a description → window-relative point + confidence, **without clicking** |
| `ocr` | All visible text via on-device Vision OCR, with pixel bounding boxes — deterministic, ~ms, no model |
| `decide` | Ask the on-device model a question about the screen — private, free |

**Actuation**

| Tool | What it does |
|---|---|
| `click` | By `ref`, or `app`+`target` (on-device grounding), or `app`+`x`,`y` (window-relative points). `double`, `button` supported |
| `type` | Text into a `ref`; `submit=true` presses Return |
| `press` | Key combos; destructive combos need `force=true` |
| `scroll` | Scroll an element by ref |
| `set_value` | Set element value directly via AX — instant, no keystrokes |
| `select` | Select an option in a list/dropdown |
| `toggle` | Checkbox/switch: `state` = on/off/omit |
| `right_click` | Context menu, semantic (headless) |
| `wait` | Sleep, or wait for text/element/window/surface/event/notification — no polling loops |
| `drag` | Ref→ref drag; requires `APPLEDIVE_HEADED=1` (physical cursor) |
| `open` | Launch app (no activate), URL (`open -g`), or file path |
| `policy` | Show effective consent policy, per-app mode |

## How pixel grounding works

`fm respond --schema` returns structured `{found, x, y, confidence, label}` —
no prompt parsing. Pixel → window-relative points via actual geometry
(scaled pixel width ÷ window bounds width = scale; no Retina assumptions),
then `agent-desktop mouse-click --window-id w-N --window-xy x,y` — headless,
doesn't raise the window or move the pointer.

## Policy & safety

- **Headless always.** appledive never passes `--headed` unless
  `APPLEDIVE_HEADED=1` is set explicitly (enables `drag`).
- **Consent config** — `~/.config/appledive/policy.json`:

```json
{
  "mode": "act",
  "allowApps": ["Safari", "Rex"],
  "denyApps": ["1Password"],
  "readonlyApps": ["Mail"],
  "auditLog": "~/.local/state/appledive/audit.jsonl"
}
```

  `allowApps` set ⇒ only those apps may be acted on (fail-closed for unknown
  apps). `denyApps` wins over everything. Ref-scoped actions resolve their app
  through recorded snapshots, so per-app rules apply to `click @ref` too.

- **Audit log** — every mutating call appends a JSONL record
  (timestamp, tool, app, detail, outcome) to `~/.local/state/appledive/audit.jsonl`.
- Destructive key combos (`cmd+q`, `cmd+shift+q`, empty-trash chords) require
  `force=true`.

Env vars:

| Var | Default | Meaning |
|---|---|---|
| `APPLEDIVE_MODE` | config/`act` | `readonly` disables all mutations |
| `APPLEDIVE_HEADED` | unset | `1` enables physical-input tools (`drag`) |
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
  `LanguageModelSession` + `@Generable` behind the same interface.
- **Native AX + ScreenCaptureKit** — drop the agent-desktop dependency once
  the semantics are proven.
- **Consent v2** — MCP elicitation prompts for risky steps (the localdive
  pattern), per-agent identity/permissions, live "who's connected" surface.
- **`fm serve`** — persistent Chat-Completions endpoint to amortize model
  cold-start across calls.
- **Drag via AX** — `AXUIElement` drag actions where apps support them,
  avoiding `--headed` entirely.

## License

MIT
