# Pattern mining: what other agents teach us

Consolidated teardown of every repo evaluated across the appledive project,
mapped to first principles. Each primitive lists its provenance — which repos
independently built it — because convergence is the signal, not any single
implementation.

## Eval lineage (provenance of this document)

| Round | Repos | Outcome |
|---|---|---|
| Skydive-clone sweep | 11 repos (opensky, freefall, localdive, skyfall, benson, altitude, opendive, OpenSkydive, Pocketdive, flashcua, NOCA) | Deep-dived localdive/skyfall/freefall → led to building appledive instead |
| Language eval | Blood (`anomalyco/blood`) | Rejected — no macOS interop, pre-alpha; Swift + MCP SDK chosen |
| Grounding models | UI-TARS-7B, ShowUI-2B, Qwen3-VL-2B, PaddleOCR-VL, LFM3-VL-2B-ComputerUse (MLX) | LFM3-VL won → llama.cpp → CoreAI port (`lfm3-vl-coreai`) |
| Agent teardown | dive, BlueSki, Skyline, tide | This round + earlier round below |
| Earlier agent teardown | localdive, skyfall, freefall (clones), Rex ecosystem (pirx, rex-desk, helpin-labs/rex, ThinkFlowLab/openSkydive, rex-* satellites) | This document |
| Benchmarks | skybench (pending), tide Realtime-Bench (first run: 0.2 reward) | tide is the live one |

## The loop, from first principles

Every repo strips to the same four primitives, with memory and policy wrapped
around:

```
PERCEIVE → DECIDE → ACT → VERIFY
   ↑__________________|
        (memory + policy)
```

Cost ordering is universal: **deterministic → tiny model → big model → human**.

Two rules every working repo obeys:

1. **Score, don't generate.** Enumerate candidates → one forward pass →
   probability → threshold → act or ask. Generation is for open-ended planning
   only. This is what makes a 2B model reliable.
2. **Verification is not optional.** Every action needs a cheap postcondition.
   Without it the loop cannot distinguish success from failure and repeats
   actions forever (observed live: tide run clicked a toggle 6×).

## Convergence table — primitives built independently by N repos

| Primitive | Repos | Best implementation |
|---|---|---|
| Screen-change verification | 5 | localdive `perception/change.py` — caret/clock-suppressed diff, settle-before-act, proof-after-act, confirmation-bound-to-screen-state |
| Ask-don't-guess escalation | 7 | skyfall `.ask`; localdive `needs_user`/`declined` codes; UI-TARS `call_user`; tide `ask`/`fail`; Skyline `leave` |
| Staleness fingerprints + re-resolve | 5 | Skyline `Targets.resolve` (twin disambiguation, relabel detect); freefall `#N` echo-rejection; Dive `isCurrent`; skyfall relocate-on-fresh-tree |
| Deterministic safety floor under model judgment | 6 | freefall layered gate + "0 = unread"; localdive risk-on-control + forbidden tier; skyfall SecondOpinion (model only adds doubt); BlueSki `SafetyGuard.evaluate`; Skyline escalate-only verdicts; Dive permission watchdog |
| Score-don't-generate decisions | 3 | skyfall router (next-token logits over route words); localdive `JevDecider` (first-token logprob + order-permuted voting + abstain); freefall typed questions |
| Cost-ordered cascade, lazy model | 4 | skyfall free stages before model spawn; localdive AX→VLM→fuzzy; appledive AX→OCR→VLM (already matches) |
| State-hash caching | 4 | skyfall `VisionCache` + `TreeFreshness` AXObserver; localdive `RadixCache` + AX snapshot memoization |
| Per-agent identity/permissions | 4 | skyfall `AgentLimits` (narrow-only) + `getpeereid`; Pirx per-client allow levels; BlueSki per-client consent; freefall per-scope consent |
| Latency ledger | 4 | freefall six clocks + replay; localdive span JSONL; skyfall per-stage `Timings`; tide machine-load accounting |
| Instant/reflex layer | 5 | skyfall rule grammar + keymap; freefall `instant.py`; BlueSki `Commands.parse` + `OSActionGraph` menu actions; Skyline `LocalRouter`; localdive instant commands |
| Uniform result contract `{ok, error, code, fix}` | 3 | localdive (nearest-name suggestions); Dive "not run" placeholders; tide `settled`/`received`/`ended` |
| Undo | 2 | Skyline tickets (mtime-verified restore); BlueSki TimeTravelUndo checkpoints |
| Fused multi-step actions | 2 | Dive `write_at_desktop` (click+select-all+type+enter); freefall DSL batched chains |
| Screenshot hygiene | 2 | Dive 1600px sweet spot, hide cursor, exclude own windows, geometry bound to image bytes |
| Coordinate verification (TargetCheck) | 1 | Dive — hit-test + unique same-role AX remap via model's own element description |
| Prompt-injection hardening of screen text | 2 | Skyline random-mark `<<<SCREEN>>>` blocks; BlueSki `PromptInjectionScanner` + `SecretRedactor` |
| Decision cascade (rules→router→element→vision) | 1 | skyfall `Cascade.swift` — the deepest single implementation |
| Speculation during partial input | 3 | skyfall `startSpeculativeDecision`; freefall partial-intent firing + warm-up; Skyline `TaskListener`/`LiveRequest` |

## appledive gap analysis — every missing primitive, with provenance

What we have: AX→OCR→VLM cascade (matches cost ordering), policy layer,
audit JSONL, native Vision OCR (better than all — they burn VLM calls for
text we get free), 20 tools, locate-without-act.

| # | Missing primitive | Provenance (who proved it) | Native Apple path |
|---|---|---|---|
| 1 | `changed` verification + `wait_for_change` | localdive change.py, BlueSki FrameGate, Skyline waitForChange, freefall app_response, Dive screen-diff | `VNGenerateImageFeaturePrintRequest` distance, `CIDifferenceBlendMode`, SCK frame diff, AXObserver invalidation |
| 2 | Action memory/dedup journal | Skyline `doubtful`/`repeats`, Dive history eviction, localdive ledger | none needed — pure state |
| 3 | Ask-don't-guess result codes | 7 repos | none needed |
| 4 | Score-don't-generate `decide` | skyfall router, localdive JevDecider, freefall questions | `CoreAIDecisionModels` (GLiNER2.5-Decide, text→label probs, ANE-capable on iOS bundle); llm-server `/v1/completions` echo+logprobs (`--variant coreai-sequential`, top_logprobs≤20) |
| 5 | Staleness fingerprints on locate results | 5 repos | AX attribute hash — trivial |
| 6 | Deterministic risk floor + forbidden tier | localdive policy.py, freefall gate.py+local.py, BlueSki SafetyGuard | NSRegularExpression + Luhn; `kAXSecureTextFieldSubrole`; SecurityAgent bundle-id denylist |
| 7 | Per-agent narrowing (intersect-only) | skyfall AgentLimits, Pirx, BlueSki, freefall | MCP `clientInfo` at initialize; `getpeereid`/`LOCAL_PEERCRED` on unix socket; NSXPC |
| 8 | Latency ledger (six clocks) | freefall, localdive, skyfall, tide | `OSSignposter`/`os_signpost` → Instruments for free; MetricKit |
| 9 | Menu/semantic action tool | BlueSki OSActionGraph | AXMenuBar walk + `NLEmbedding`/`NLContextualEmbedding` match → AXPress |
| 10 | Fused field-fill tool | Dive write_at | composition of existing tools |
| 11 | Screenshot hygiene for VLM | Dive | `CGImageSource` thumbnail (have); hide cursor via SCK `showsCursor=false`; exclude own windows via SCK content filter |
| 12 | TargetCheck coord verification | Dive | AX hit-test `AXUIElementCopyElementAtPosition` |
| 13 | Injection/secret marking on returned text | Skyline, BlueSki | none needed — output formatting |
| 14 | Undo tickets | Skyline, BlueSki | `NSWorkspace` state + clipboard snapshot; mtime checks |
| 15 | Instant-command fast path | 5 repos | NSRegularExpression grammar — but only if appledive gains a planner lane |

## Native Apple primitives — the layer we haven't mined

The repos are cross-platform; we are not. Several "missing" primitives are
free on macOS:

| Need | Native primitive | Notes |
|---|---|---|
| Screen-change detection | `VNGenerateImageFeaturePrintRequest` + `computeDistance` | Perceptual hash — ignores caret blink, AA noise, small deltas. Better than pixel-diff for "did it meaningfully change". `CIDifferenceBlendMode` for raw diff on GPU. |
| AX tree invalidation | `AXObserver` notifications (`kAXValueChangedNotification`, `kAXUIElementDestroyedNotification`, 15+ types) | skyfall's `TreeFreshness` uses exactly this — cache the walk, invalidate on notify, adaptive TTL |
| Element semantic matching | `NLContextualEmbedding` (NaturalLanguage) | On-device sentence embeddings, multilingual — skyfall uses it for menu-command matching, localdive-style fuzzy ranking |
| Text detection in image | `VNRecognizeTextRequest` | Already have (OCR.swift) — keep it ahead of VLM always |
| Saliency / "where to click" priors | `VNGenerateAttentionBasedSaliencyImageRequest`, `VNGenerateObjectnessBasedSaliencyImageRequest` | Vision framework ships saliency maps — could bias/verify VLM grounding for free |
| Decision model (text→probs) | `CoreAIDecisionModels` + `decision-runner` in coreai-models | GLiNER2.5-Decide bundles; `macos/` AND `ios/` export recipes (iOS = Neural Engine). classify(text, tasks) → per-label probabilities in one call |
| Prompt scoring | llm-server `/v1/completions` `echo+logprobs` | Requires `--variant coreai-sequential`; `top_logprobs` ≤20 — enables score-don't-generate on our own weights |
| Telemetry | `OSSignposter` (`os_signpost`) | Free Instruments integration; MetricKit for aggregate metrics |
| Agent identity | MCP `clientInfo` (protocol-native); `getpeereid` on unix socket; NSXPC | skyfall's AgentRelay pattern maps directly |
| Takeover detection | `NSEvent.addGlobalMonitorForEvents` / `CGEventGetLocation` polling | localdive TakeoverWatcher = 50ms cursor poll; trivial in Swift |
| Kill switch | global Esc monitor | Skyfall double-Esc, BlueSki F8/F9/F10 carbon hotkeys |
| STT (future voice) | `SFSpeechRecognizer` on-device; **SpeechAnalyzer/SpeechTranscriber** (macOS 26, the modern API — Parakeet-class on-device); `AVSpeechSynthesizer` TTS | Skyline's Parakeet+Silero+SmartTurn stack is the reference if we outgrow Apple APIs |
| Window/display geometry | `NSScreen`, `CGWindowList`, `SCShareableContent`, `list-displays` scale factors | already in use via agent-desktop |
| Batch actions | agent-desktop `batch` (bounded JSON command batch) | unwrapped — check semantics before use |

## agent-desktop surface audit — what we don't wrap yet

appledive wraps ~20 of agent-desktop's commands. Unwrapped gems:

- `check`/`uncheck` — idempotent checkbox/switch set (vs our `toggle` which flips blindly)
- `expand`/`collapse`, `scroll-to`, `focus`, `select` — semantic AX ops
- `wait --wait-for role:text` / `--wait-for-gone` — element/text/window
  appearance waits with timeout (our `wait` wraps some of this; verify parity)
- `get`/`is` — read element property/state directly
- Window management: `resize-window`, `move-window`, `minimize`, `maximize`,
  `restore`, `focus-window` — we have none of these
- `list-surfaces`, `open-system-surface` — sheets/menus/notification-center
- Notifications: `list-notifications`, `dismiss-notification`,
  `notification-action` — a whole surface we don't expose
- Clipboard: `clipboard-get/set/clear`
- `list-displays` with scale factors — multi-monitor correctness
- `batch` — bounded sequential JSON command batch
- `cursor-overlay`, `session`, `trace` — observability
- `mcp` — agent-desktop is itself an MCP server over stdio (alternate
  integration path; we wrap the CLI instead — revisit if the CLI surface
  diverges from the MCP surface)
- `sandbox` — provider-managed local sandboxes
- FFI: C ABI for embedding (`agent-desktop skills get ffi`)

agent-browser (Vercel Labs) is the web counterpart — composition, not
competition: appledive owns native apps, agent-browser owns pages. The
interesting borrow is its snapshot/ref discipline, which agent-desktop
already matches.

## Decision models — when they're relevant

Liquid's d1 series (d1.3, d1-2B, d1-Omni-2B, d1-omni-600M) are purpose-built
classification/routing/scoring models: one call → calibrated probabilities
over a fixed label set. This is the commercial version of the
score-don't-generate pattern (skyfall router logits, localdive JevDecider,
freefall typed questions).

**We may not need to wait for them — the primitive already exists locally:**

- `CoreAIDecisionModels` in coreai-models: `classify(text, tasks)` →
  per-label probabilities, GLiNER2.5-Decide bundles, macOS **and iOS**
  export recipes (iOS targets Neural Engine). `decision-runner` CLI ships.
- llm-server `/v1/completions` supports `echo` + `logprobs` +
  `top_logprobs` (≤20) under `--variant coreai-sequential` — score-don't-
  generate on our existing LFM3 weights without a new model.

Where a decision model earns its place in our stack:

| Use | Today | With decision model |
|---|---|---|
| `decide` tool (risk? done? which?) | generative fm/VLM call, parse text | one call → calibrated probs + `unknown` abstain |
| Routing (which cascade stage / escalate?) | implicit in code | scored route + threshold → ask |
| Element disambiguation | AX fuzzy + VLM | score candidates in one pass |
| Stuck/loop detection | none | "is this situation identical to t-1?" classifier |
| Verification ambiguity | screen diff only | diff says "changed?"; decision model says "changed *correctly*?" |

Text-domain decisions (risk words, element names, AX summaries) fit
GLiNER-Decide today. Vision-domain decisions still need the VLM or
logprob-scored completions. d1-Omni would cover both but needs a CoreAI
port (not in upstream registry — 18 LLM families, no Liquid/d1 yet; our
fork already proved the port path with LFM3-VL).

## What NOT to copy

- Voice pipelines (Skyline Parakeet stack, freefall speculation) — file
  under "phase 2 voice front-end", Super Whisper covers STT today
- Planner loops (`run_task` in localdive/freefall, agent loops in dive/
  Skyline) — the client agent IS the planner; appledive stays a tool server
- Learned reflex caches (BlueSki ReflexEngine) — premature; revisit after
  usage data exists
- Line-streamed action DSLs (freefall, Skyline, BlueSki) — MCP constrains
  us to JSON tool calls; steal semantics (truncated-line-never-runs,
  StreamGuard dedup) only if we build a native loop
- Single-flight MCP mutexes (BlueSki) — wrong for a server
- Hand-maintained phrase tables at scale (BlueSki Commands.swift,
  freefall instant.py) — brittle; keep deterministic sets tiny
- Skyfall's alpha LiteRT-LM dependency — the *patterns* transfer, the
  runtime doesn't (we have CoreAI)

## Recommended build order (evidence-ranked)

1. **Verification**: `changed` flag + `wait_for_change` on action results
   (Vision feature-print or frame diff; localdive change.py semantics:
   caret/clock suppression, dirty-rect return)
2. **Result contract**: `{ok, code, fix, suggestions}` everywhere;
   `needs_user`/`unsure`/`not_found` codes (localdive)
3. **Action journal**: signature → outcome dedup + "unsure" propagation
   (Skyline doubtful/repeats)
4. **Staleness**: locate results carry fingerprint; act tools re-validate
5. **Risk floor**: deterministic irreversible-action tables + forbidden
   tier for system dialogs (localdive/freefall), above current policy
6. **`decide` upgrade**: score-don't-generate via logprobs or
   CoreAIDecisionModel for text-domain questions
7. **Per-agent narrowing**: clientInfo → intersect-only allow lists
   (skyfall AgentLimits)
8. **Latency ledger**: OSSignposter spans → audit JSONL (freefall six clocks)
9. **Menu tool**: AXMenuBar → match → AXPress (BlueSki OSActionGraph)
10. **Unwrapped agent-desktop surface**: check/uncheck, expand/collapse,
    window ops, notifications, clipboard, wait selectors
