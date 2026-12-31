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
| `locate` | Find element by description — cascade: AX fuzzy-match (returns `ref`) → Vision OCR text match → optional VLM (`model=true`). Does not click |
| `ocr` | All visible text via on-device Vision OCR, with pixel bounding boxes — deterministic, ~ms, no model |
| `decide` | Ask the on-device model a question about the screen — private, free |

**Actuation**

| Tool | What it does |
|---|---|
| `click` | By `ref`, or `app`+`target` (locate cascade — AX ref click when possible, else pixel), or `app`+`x`,`y`. `double`, `button` supported |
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

## How locate works — measured, not guessed

`benchmarks/ground.py` scores each strategy against AX-tree ground truth on
real windows (Safari web content, TextEdit). Results on this machine:

| Strategy | Located | Hit | Notes |
|---|---|---|---|
| AX fuzzy-match | ~all labeled controls | ~100% | instant, returns a `ref` — the primary path |
| Vision OCR + text match | ~18% of targets | **86%** (6/7) | deterministic, ~0.5s per window; blind to icon-only toolbars |
| **LFM3-VL-2B-ComputerUse** (CoreAI, int4) | 15/15 | **83%** (25/30) TextEdit | specialist GUI model, **~2s** — the model tier |
| LFM3-VL-2B-ComputerUse (llama.cpp Q4_K_M) | 13/15 | 77% (23/30) TextEdit | same weights via GGUF, ~3s |
| UI-TARS-7B-DPO-4bit (MLX) | 15/15 | 67% (10/15) TextEdit | specialist GUI model, ~11s/call — slower, heavier |
| Qwen3-VL-2B-4bit (MLX) | most | 17% | generalist VLM, ~2-3s |
| ShowUI-2B-4bit (MLX) | ~1/15 | ~0% | needs its native prompt format; deprioritized |
| fm/AFM VLM grounding | **0/38** | 0% | AFM does captioning/OCR-level vision, **not coordinate regression** — schema, normalized coords, and grid-prompting all failed |

Consequences baked into the design:

- `locate`/`click target` cascade **AX → OCR → (opt-in) model**. An AX hit
  upgrades to a semantic ref click — better than any pixel.
- The model tier is **LFM3-VL-2B-ComputerUse** with two interchangeable
  backends in `Grounder.swift`:
  - **CoreAI `llm-server`** (preferred): the `.aimodel` export from
    [`lfm3-vl-coreai`](https://github.com/shlomokabareti/lfm3-vl-coreai) —
    int4 decoder + int4 vision in a ~1.5 GB bundle, measured **25/30 @
    ~2s** on TextEdit (see `benchmarks/COREAI.md`). Streams with
    early-abort at the first coordinate and un-pads the server-side
    1024px pad strategy. Enable with `APPLEDIVE_GROUND_BACKEND=coreai`;
    lazy-spawns `llm-server` on ports 8790-8794 when the bundle +
    `~/Projects/coreai-models` build are present.
  - **llama.cpp `llama-server`** (GGUF + mmproj): 23/30 @ ~3s, lazy-spawn
    on ports 8766-8770 as before.
  Both parse the model's observed coordinate formats and fall back to
  `fm` grounding if the server can't start. `APPLEDIVE_GROUND_URL`
  points at any running compatible server — the backend is auto-detected
  from `/v1/models` (`capabilities`/`owned_by: coreai` ⇒ CoreAI protocol).
- `fm` is kept for what it's actually good at: screen **comprehension**
  (`decide`, `look` + `question`) — ~0.5s warm via the persistent
  `fm serve` endpoint it now spawns lazily (falls back to `fm respond`).
- For unlabeled/canvas targets the real grounder is **the harness agent
  itself**: `look` returns the image; frontier multimodal models localize
  far better than AFM. appledive's job is handing them clean pixels +
  deterministic text boxes, which it now does.
- Specialist local VLMs are now **measured and ranked**: LFM3-VL-2B-CU is
  the shipped model tier; UI-TARS-7B remains a heavier alternative behind
  `mlx_vlm.server`. Neither is a default — AX+OCR+harness vision cover the
  common case for free.
- Pixel → window-point mapping uses measured geometry (pixel width ÷ window
  bounds width), never Retina assumptions. Headless `mouse-click
  --window-id --window-xy` — no focus theft.

Reproduce: `python3 benchmarks/ground.py --app Safari --app TextEdit`
(engines: `ocr`, `lfmc` for the shipped LFM3 grounder, `uitars`, `showui`,
`mlx`, `fm`).

### Grounder setup (optional)

Two interchangeable backends; AX+OCR cover the common case without either.

**CoreAI (preferred)** — export the `.aimodel` bundle once via
[`lfm3-vl-coreai`](https://github.com/shlomokabareti/lfm3-vl-coreai)
(`scripts/setup.sh && scripts/export.sh`), which lands it at
`~/.local/share/appledive/models/lfm3-vlm-4bit-vq/lfm3_vl_2b_computeruse`,
with a built `llm-server` at
`~/Projects/coreai-models/.build/out/Products/{Release,Debug}/llm-server`.
Then `APPLEDIVE_GROUND_BACKEND=coreai` makes `model=true` calls lazy-spawn
it on ports 8790-8794 (~10-20s model load once, ~2s per locate after).
`APPLEDIVE_COREAI_SERVER` / `APPLEDIVE_COREAI_BUNDLE` override the binary
and bundle paths.

**llama.cpp** — the model tier needs two GGUFs (~1.5 GB) from
<https://huggingface.co/Uddipan242/LFM3-VL-2B-ComputerUse> (`gguf/` dir):

```bash
mkdir -p ~/.local/share/appledive/models
curl -L -o ~/.local/share/appledive/models/LFM3-VL-2B-ComputerUse-Q4_K_M.gguf \
  https://huggingface.co/Uddipan242/LFM3-VL-2B-ComputerUse/resolve/main/gguf/LFM3-VL-2B-ComputerUse-Q4_K_M.gguf
curl -L -o ~/.local/share/appledive/models/mmproj-LFM3-VL-2B-ComputerUse-F16.gguf \
  https://huggingface.co/Uddipan242/LFM3-VL-2B-ComputerUse/resolve/main/gguf/mmproj-LFM3-VL-2B-ComputerUse-F16.gguf
brew install llama.cpp   # provides /opt/homebrew/bin/llama-server
```

First `model=true` call lazy-spawns `llama-server` (~25s model load once);
subsequent calls ~3s. `APPLEDIVE_GROUND_URL=http://127.0.0.1:PORT` uses an
already-running compatible server instead of spawning — the backend
(CoreAI vs llama.cpp protocol) is auto-detected from `/v1/models`.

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
  "agents": {
    "devin-bench": { "mode": "readonly" },
    "trusted-agent": { "allowApps": ["Safari"] }
  },
  "auditLog": "~/.local/state/appledive/audit.jsonl"
}
```

  `allowApps` set ⇒ only those apps may be acted on (fail-closed for unknown
  apps). `denyApps` wins over everything. Ref-scoped actions resolve their app
  through recorded snapshots, so per-app rules apply to `click @ref` too.

  **Per-agent rules** (`agents`, keyed by the MCP `clientInfo.name` from the
  initialize handshake) accept the same fields and can only **tighten**,
  never loosen: the effective mode is the most restrictive of the global
  config and the agent's entry. An agent with `allowApps: ["Safari"]` gets
  readonly everywhere else; an agent with `mode: "readonly"` can't mutate
  at all — even if the global config says `act`.

- **Audit log** — every mutating call appends a JSONL record
  (timestamp, tool, app, MCP client name, detail, outcome) to
  `~/.local/state/appledive/audit.jsonl`. The client name comes from the
  initialize handshake (`clientInfo`), so Devin/Grok/Antigravity calls are
  distinguishable.
- Destructive key combos (`cmd+q`, `cmd+shift+q`, empty-trash chords) require
  `force=true`.

Env vars:

| Var | Default | Meaning |
|---|---|---|
| `APPLEDIVE_MODE` | config/`act` | `readonly` disables all mutations |
| `APPLEDIVE_HEADED` | unset | `1` enables physical-input tools (`drag`) |
| `APPLEDIVE_AD_BIN` | auto-detect | Override agent-desktop binary path |
| `APPLEDIVE_GROUND_URL` | unset | OpenAI-compatible grounder endpoint (backend auto-detected); unset = lazy-spawn per `APPLEDIVE_GROUND_BACKEND` |
| `APPLEDIVE_GROUND_BACKEND` | unset | `coreai` = lazy-spawn CoreAI `llm-server` (8790-8794); unset = llama.cpp GGUFs (8766-8770) |
| `APPLEDIVE_COREAI_SERVER` | auto | `llm-server` binary path for the CoreAI backend |
| `APPLEDIVE_COREAI_BUNDLE` | auto | `.aimodel` bundle dir for the CoreAI backend |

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
- **Consent v2 (partial)** — per-agent policy rules shipped (tighten-only,
  keyed on `clientInfo.name`). Remaining: MCP elicitation prompts for risky
  steps (the localdive pattern) and a live "who's connected" surface.
- **Grounder hardening** — LFM3-VL-2B-CU shipped as the model tier (73%
  measured). Remaining: Q8_0 quant if Q4_K_M shows artifacts (model card
  flags `smoke_passed: false`), SAM 3 segmentation as an alternate
  primitive if point-grounding plateaus (needs Xcode 27 + HF gate), and
  trying `model=true` by default for apps where AX+OCR coverage is poor.
- **Drag via AX** — `AXUIElement` drag actions where apps support them,
  avoiding `--headed` entirely.

## License

MIT
