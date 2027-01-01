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

**Antigravity (`agy`)**

```bash
agy mcp add --env APPLEDIVE_CLOUD=1 appledive /absolute/path/to/appledive/.build/release/appledive
```

## Cloud-agent mode (`APPLEDIVE_CLOUD=1`)

The default deployment is "local": appledive's optional model legs (`fm`,
the LFM3-VL CoreAI grounder, the d1-2B `judge`) are available to whichever
agent connects. For a **cloud-hosted agent brain** — Antigravity, Devin,
Claude Code — run with `APPLEDIVE_CLOUD=1` and *no local model can spawn*:

- `decide` and `judge` return a clean error — the agent answers/judges from
  `state`/`look` output itself.
- `look`'s `question` param is ignored (image still returned).
- `locate`/`click` `model=true` is ignored — AX → OCR only, with a hint to
  ground from `look` pixels instead. This matters: `model=true` would
  otherwise lazy-spawn a multi-GB `llm-server`.
- `status` reports `mode: cloud` and skips all model probes.
- Server `instructions` tell the agent it is the brain.

Everything else is unchanged: AX tree, Vision OCR, screenshots, all
actuation tools, verification, journal, and policy (per-agent rules still
key on `clientInfo.name` — agy identifies as `antigravity-client`).

The agent does its own grounding from `look` images — frontier multimodal
models localize better than any local 2B grounder we measured, and it costs
the agent tokens instead of RAM.

## Tools

**Perception**

| Tool | What it does |
|---|---|
| `status` | agent-desktop permissions + fm model + policy + audit path |
| `windows` | List windows: ids, titles, bounds, focus |
| `state` | One-call situation report: focused window, OCR text lines (window-relative points), interactive AX elements with refs, and `screen: changed/UNCHANGED` vs the last call — the cheap per-turn read; use `look` only when pixels are needed |
| `look` | Screenshot → image + optional on-device answer (`question`). Downscaled to `maxSide` px (default 1600) |
| `snapshot` | Accessibility tree with `@ref` ids — the cheap path |
| `find` | Search the AX tree by role/name/text/value |
| `locate` | Find element by description — cascade: AX fuzzy-match (returns `ref`) → Vision OCR text match → optional VLM (`model=true`). Does not click |
| `ocr` | All visible text via on-device Vision OCR, with pixel bounding boxes — deterministic, ~ms, no model |
| `decide` | Ask the on-device model a question about the screen — private, free |
| `judge` | Typed decisions via local d1-2B (`/v1/systemone`): noul/choice/score/number/box questions over text, JSON, or a screenshot — calibrated probabilities, one forward pass, zero generated tokens. Low confidence → escalate, don't guess |
| `inspect` | Read one element property/state by `ref` (text/value/title/bounds/role/states, or visible/enabled/checked/focused/expanded/selected) — cheaper than a fresh snapshot |
| `displays` | Connected displays with bounds and scale factor — for multi-monitor coordinate mapping |
| `apps` | Running GUI applications (pid, name, active) |
| `surfaces` | An app's live AX surfaces — window, menu, sheet, popover, alert |
| `notifications` | Notification Center: `action=list` (default) or dismiss/dismiss_all/press with identity checks |

**Actuation**

| Tool | What it does |
|---|---|
| `click` | By `ref`, or `app`+`target` (locate cascade — AX ref click when possible, else pixel), or `app`+`x`,`y`. `double`, `button` supported |
| `type` | Text into a `ref`; `submit=true` presses Return |
| `press` | Key combos; destructive combos need `force=true` |
| `scroll` | Scroll an element by ref |
| `scroll_to` | Scroll an element into the visible area |
| `set_value` | Set element value directly via AX — instant, no keystrokes |
| `select` | Select an option in a list/dropdown |
| `toggle` | Checkbox/switch: `state` = on/off (idempotent check/uncheck) or omit to toggle |
| `set_expanded` | Expand/collapse a disclosure or tree item — idempotent |
| `focus` | Set keyboard focus on an element by `ref` |
| `right_click` | Context menu, semantic (headless) |
| `wait` | Sleep, or wait for text/element/window/surface/event/notification — `screen=true` waits for a visible pixel change (native diff, `screenTimeout` ms) |
| `drag` | Ref→ref drag; requires `APPLEDIVE_HEADED=1` (physical cursor) |
| `window` | Minimize/maximize/move/resize/focus/restore — `focus`/`restore` need `APPLEDIVE_HEADED=1` |
| `clipboard` | Get/set/clear the system clipboard (set/clear are audited mutations) |
| `quit` | Graceful app quit; `force=true` terminates (destructive) |
| `system_surface` | Open a shell surface (macOS: `notification-center`) |
| `open` | Launch app (no activate), URL (`open -g`), or file path |
| `batch` | Sequential non-atomic batch of agent-desktop commands (`{command, args}` pairs, snake_case args, max 64) — one call, many actions. Read-only commands pass free; mutating entries are policy-checked per resolved app (`app`/`window_id`/`@ref`s) and the whole batch is rejected up front if any entry is denied |
| `policy` | Show effective consent policy, per-app mode |

**Verification** — every mutating tool on an app window is automatically
verified: appledive fingerprints the window before and after the action
(tiny grayscale frame via CoreGraphics, ~160px) and appends a `verify:` line
to the result — `screen changed (x% px, dirty rect)` or `no visible change`.
Identical actions repeated within 20s get a `repeat:` streak warning so
clients can break out of click loops instead of burning the task budget.
Disable with `APPLEDIVE_VERIFY=0`; debug with `APPLEDIVE_DEBUG=1`.
Windows on other Spaces or without AX exposure can't be screenshotted —
verification silently skips those (journal still records the action).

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
- The model tier is **LFM3-VL-2B-ComputerUse** via CoreAI `llm-server`:
  the `.aimodel` export from
  [`lfm3-vl-coreai`](https://github.com/shlomokabareti/lfm3-vl-coreai) —
  int4 decoder + int4 vision in a ~1.5 GB bundle, measured **25/30 @
  ~2s** on TextEdit (see `benchmarks/COREAI.md`; llama.cpp GGUF on the
  same weights scored 23/30 @ ~3s and is no longer a backend). Streams
  with early-abort at the first coordinate and un-pads the server-side
  1024px pad strategy. `Grounder.swift` lazy-spawns `llm-server` on
  ports 8790-8794 when the bundle + `~/Projects/coreai-models` build are
  present, parses the model's observed coordinate formats, and falls
  back to `fm` grounding if the server can't start.
  `APPLEDIVE_GROUND_URL` points at any running CoreAI vision server
  (verified via `/v1/models` `capabilities`/`owned_by: coreai`).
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

AX+OCR cover the common case without any model. For the model tier,
export the `.aimodel` bundle once via
[`lfm3-vl-coreai`](https://github.com/shlomokabareti/lfm3-vl-coreai)
(`scripts/setup.sh && scripts/export.sh`), which lands it at
`~/.local/share/appledive/models/lfm3-vlm-4bit-vq/lfm3_vl_2b_computeruse`,
with a built `llm-server` at
`~/Projects/coreai-models/.build/out/Products/{Release,Debug}/llm-server`.

First `model=true` call lazy-spawns `llm-server` on ports 8790-8794
(~10-20s model load once, ~2s per locate after).
`APPLEDIVE_COREAI_SERVER` / `APPLEDIVE_COREAI_BUNDLE` override the binary
and bundle paths. `APPLEDIVE_GROUND_URL=http://127.0.0.1:PORT` uses an
already-running CoreAI vision server instead of spawning (verified via
`/v1/models`).

### Decision model — d1-2B (optional, for `judge`)

`judge` proxies Liquid's **d1-2B** decision model — calibrated typed answers
(noul/choice/score/number/box) in one forward pass, zero generated tokens.
It is not part of coreai-models; run the official GGUF via llama.cpp:

```bash
# one-time (~2GB)
curl -L -o ~/.local/share/d1/d1-2B-Q8_0.gguf \
  https://huggingface.co/LiquidAI/d1-2B-GGUF/resolve/main/d1-2B-Q8_0.gguf
curl -L -o ~/.local/share/d1/mmproj-d1-2B-Q8_0.gguf \
  https://huggingface.co/LiquidAI/d1-2B-GGUF/resolve/main/mmproj-d1-2B-Q8_0.gguf

# serve (text+image decisions; omit --mmproj for text-only)
llama-server -m ~/.local/share/d1/d1-2B-Q8_0.gguf \
  --mmproj ~/.local/share/d1/mmproj-d1-2B-Q8_0.gguf \
  -b 8192 -ub 8192 --port 8095
```

`APPLEDIVE_D1_URL` overrides the endpoint (default `http://127.0.0.1:8095`);
`status` reports whether it's up. Q8_0 keeps `number`/`box` answers faithful —
Q4_K_M shifts them. Note zero-shot sensitivity: phrase `state` as structured
JSON and `instructions` precisely, batch redundant questions per call, and
treat confidence < ~0.7 as "escalate" rather than a verdict.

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
| `APPLEDIVE_GROUND_URL` | unset | CoreAI vision-server endpoint (verified via `/v1/models`); unset = lazy-spawn llm-server with local bundle |
| `APPLEDIVE_D1_URL` | `http://127.0.0.1:8095` | d1-2B decision server (`llama-server /v1/systemone`) for `judge` |
| `APPLEDIVE_COREAI_SERVER` | auto | `llm-server` binary path for the grounder |
| `APPLEDIVE_COREAI_BUNDLE` | auto | `.aimodel` bundle dir for the grounder |
| `APPLEDIVE_VERIFY` | on | `0` disables before/after screen-change verification on mutations |
| `APPLEDIVE_DEBUG` | unset | `1` logs verify-path diagnostics to stderr |
| `APPLEDIVE_CLOUD` | unset | `1` disables all local-model legs (fm, CoreAI grounder, d1 judge) — for cloud-agent brains |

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
