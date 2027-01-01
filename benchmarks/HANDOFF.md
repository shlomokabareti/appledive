# Handoff — local-first macOS agent stack (session state)

Written before a machine restart. Everything below is measured, not assumed.
Last commit before this file: `fa7771d` (agent-VLM benchmark + Calculator reset).

## UPDATE 2026-01-01 — cloud-agent version landed

Shlomo called the pivot: keep everything, but support a **cloud-model coding
agent as the brain with zero local models**. Implemented as `APPLEDIVE_CLOUD=1`:

- All local-model legs hard-disabled: `decide`, `judge`, `look?question`,
  `locate`/`click model=true` (the last one matters — it would otherwise
  lazy-spawn the multi-GB CoreAI llm-server). Clean errors/notes redirect the
  agent to `state`/`look` + its own vision.
- `status` reports `mode: cloud`; server `instructions` switch to
  cloud-agent wording at startup.
- Deterministic layer untouched: AX, Vision OCR, screenshots, actuation,
  verify/journal/policy.
- Wired and verified end-to-end: `agy mcp add --env APPLEDIVE_CLOUD=1
  appledive <release-binary>`; agy (`antigravity-client`, gemini-helium-low)
  called `status` and `state` correctly against the live screen.

The local-model brain work below is preserved as the "local version" —
benchmarks/, brains, and all optional legs still work when
`APPLEDIVE_CLOUD` is unset. Open question for the cloud version: run the
W-task suite with agy as the driver (same grading) to get the A/B against
the local actors.

### Follow-up: `batch` tool + background-input validation (same day)

Primitive audit against agent-desktop's native surface cut the planned
additions to exactly one: `batch` — a thin pass-through to
`agent-desktop batch` (sequential, non-atomic, 64-entry cap, shared
`appledive` session so refs resolve). appledive adds what agent-desktop
can't: per-entry policy (read-only whitelist passes free; mutating
entries resolve apps via `app`/`window_id`/`@ref`s and each must satisfy
act mode — whole batch rejected up front if any entry is denied),
dangerous-combo check on `press` entries, audit+journal, and
snapshot→app recording for refs minted inside the batch.

Empirically validated on real background apps (Calculator + Safari,
frontmost stayed Rex throughout):

- `mouse-click --window-id --window-xy` on a NON-focused window: **works** —
  agent-desktop hit-tests the point to an AX element and delivers AXPress.
  Calculator digits and a Safari GitHub "Quick search" dialog both opened
  and dismissed with zero focus theft. Caveat: resolution is semantic —
  non-AX pixel targets (canvas/custom-drawn) are untested and may fall back
  to physical delivery.
- `press <combo> --app <App>` on background: **works** via
  CGEventPostToPid (Calculator accepted digits unfocused).
- `press <combo> --window-id` on background: **fails closed** — "window
  does not hold keyboard focus; no key was sent".
- `press escape --app Safari` reached the process but the page-level
  keydown did NOT fire (window not key) — DOM handlers in web content may
  not see backgrounded keys. AX paths (`click` ref, `type`, `set_value`)
  are unaffected. Clipboard-set + press cmd+v remains the fallback for
  non-AX text fields.

Deleted from the plan as unproven need: stall signal (cloud agent reads
verify:/UNCHANGED lines itself), image-space click coords (`look` already
returns scale), check/uncheck (`toggle` already takes idempotent
`state=on/off`), coord-transform helpers.

### Cloud W-suite result — agy 3/3 (same day)

`benchmarks/cloud_brain.py` runs W1–W3 through `agy --print
--output-format stream-json` (agy owns the loop via its appledive MCP
connection; the driver owns setup, grading, SkyCUA-shaped JSONL:
stop_reason/steps/turns/seconds/verdict). Transcript:
`transcripts/cloud_w123.jsonl`.

| Task | Result | Steps | Time | Notes |
|---|---|---|---|---|
| W1 Calc 15+27 | PASS | 2 | 32s | `open` + one 7-click `batch` |
| W2 Finder→Downloads | PASS | 1 | 28s | single sidebar ref click |
| W3 Safari new tab | PASS | 8 | 119s | recovered from 5 failed calls |

vs local actors: ShowUI fixated on W1, LFM3 brains couldn't plan, W2 hit
the judge false-positive, W3 died mid-task. The frontier cloud brain
went 3/3 — the planning gap the 2Bs couldn't cross is real.

W3's failure trail taught the sharpest boundary yet, now in the `press`
tool description: **plain keys reach backgrounded apps
(CGEventPostToPid), but cmd/ctrl/opt chords that fire menu shortcuts
require frontmost** (agent-desktop `background_chord`, fails closed).
agy burned 5 calls learning it, then routed through the File→New Tab
menu item's AX ref — exactly the semantic path the description now
recommends upfront. Also seen: `click` on elements without an
advertised action fails closed (`supported_action`) — agents recover
via fresh snapshot + `find`.

## The one-paragraph version

We're building a local-first GUI agent for macOS: small models perceive, decide,
and act — no cloud. The architecture that emerged from measurement is a
**specialist cascade**: cheap deterministic perception first (AX tree → OCR →
VLM pixels), a generative "hands" model that turns screenshots into actions,
and d1-2B as the calibrated decision/judge layer. Every model fails outside
its training distribution; every win came from matching role to capability.

## The stack (what exists today)

```
perceive   appledive `state`/`look`/`locate` — AX → OCR → VLM cascade
           (Locate.find; VLM leg is opt-in via model:true — see Open Q1)
act        appledive `click`/`type`/`press`/`scroll` — ref (AX) or x,y pixels
judge      appledive `judge` tool → d1-2B (text+vision, calibrated probs)
actors     benchmarks/agent_vlm_brain.py — ShowUI-2B or LFM3-VL as whole-loop
brains     benchmarks/local_brain.py — LFM3-1.7B text brain (tool calls)
exec       agent-desktop (pixel clicks need target app frontmost — AppKit
           delivers mouseDown only to the key window)
```

## Measured capability map (the findings that matter)

| Role | Model | Verdict |
|---|---|---|
| Decisions/done? | **d1-2B** (systemone :8096, gguf :8095) | Works. Vision judge verified T5 (done_p=0.977). Needs concrete perceptual questions — "is goal achieved?" flatlines ~0.06, "does display show 408?" works. Judge answers are only as good as the question. |
| Short-horizon act | **ShowUI-2B** (:8791, mlx_vlm) | T5 PASS end-to-end in 2 steps. Dead-on pixel grounding ~2s/action. BUT fixates on one position for multi-step tasks (Calculator ×15). No trajectory planning at 2B. |
| Grounding specialist | **LFM3-VL-2B-ComputerUse** (:8790) | ~73% grounding benchmark; misses dense/small targets; verbose (~4s warm after 30s first-call recompile). Failed as whole-loop actor (couldn't self-judge done — but that role belongs to d1 anyway). |
| Text planning | **LFM3-1.7B** (:8097 f16, :8098 4bit) | Cannot reliably plan multi-step GUI sequences. In clean env emits REAL element names via locate:ax (earlier "invented names" conclusion was environment pollution — see below). Still garbles action order, ~25% parse fails. f16 cleaner than 4bit, same score. |

**Role boundaries are sharp**: actors shouldn't judge done (d1 does),
grounders shouldn't plan (actors do), tiny LLMs can't copy observed element
names reliably enough for AX grounding (they can when env is clean, barely).

## Benchmark results so far

- **T5 NoAX** (synthetic canvas app): PASS via text-brain→VLM-grounder AND
  via ShowUI whole-loop (`judge_done`, 2 steps). Proved the cascade + judge.
- **T1/T4 Calculator**: FAIL cap on every brain — BUT see env bug below;
  clean-mode rerun shows real element names, failure is now sequence planning.
- **W-tasks (real apps, new)**: W1 Calculator 15+27 — ShowUI FAIL (fixation).
  W2 Finder→Downloads — judge false-positive (done=0.726 on Home window,
  grade failed, episode hard-ended). W3 Safari tab — run died mid-task on
  **disk full**. computeruse actor A/B not yet run.

## Environment landmines (cost us real results)

- **Calculator persists units-conversion mode** across launches → every calc
  task was impossible until `setup_calc` added detect+`defaults delete
  com.apple.calculator` reset. Lesson: app-persisted UI state is a benchmark
  validity hazard; fixture setup must verify solvable start state.
- **Disk hit 100%** — killed a run mid-task on ENOSPC. Freed ~20G by clearing
  `~/Library/Caches/coreai-cache` (compiled model shapes — regenerates,
  costs ~30s/shape recompile on next launch) + Spotify/ShipIt caches.
- **Pixel clicks need frontmost**: `Driver._activate(app)` before every
  pixel click/press. frontmost decays when user is in another app.
- **d1 judge degraded to ~18s/call after 2h uptime** — restart fixes it
  (now ~0.5-3.5s/call).
- Spotify/Music AppleScript hangs on this machine — don't build tasks on them.
- OCR coords drift ±20pt between `state` calls — verify stability before
  trusting OCR-derived click positions.

## Restarting everything (exact commands)

```bash
# memguard (kills runaway memory)
nohup ~/.local/bin/memguard.sh 22 6 &

# d1 judge — native (preferred, has vision grids)
cd ~/Projects/coreai-models && nohup .build/out/Products/Debug/systemone-runner \
  --bundle exports/d1-2b --serve 8096 > /tmp/d1exp/systemone-8096.log 2>&1 &

# d1 judge — gguf fallback (APPLEDIVE_D1_URL selects backend)
cd ~/.local/share/d1 && nohup llama-server -m d1-2B-Q8_0.gguf \
  --mmproj mmproj-d1-2B-Q8_0.gguf -b 4096 -ub 4096 --port 8095 \
  > /tmp/d1exp/llama-8095.log 2>&1 &

# LFM3-1.7B f16 text brain
cd ~/Projects/coreai-models && nohup .build/out/Products/Release/llm-server \
  --model exports/lfm3_1_7b_dynamic --port 8097 > /tmp/d1exp/lfm3-f16.log 2>&1 &

# LFM3-VL-2B-ComputerUse (grounder / computeruse actor)
cd ~/Projects/coreai-models && nohup .build/out/Products/Release/llm-server \
  --model ~/.local/share/appledive/models/lfm3-vlm-4bit-vq/lfm3_vl_2b_computeruse \
  --port 8790 --server-model-name lfm3_vl_coreai > /tmp/d1exp/vl-8790.log 2>&1 &

# ShowUI-2B agent-VLM (showui actor)
cd /tmp && nohup ~/.venvs/mlx-vlm/bin/mlx_vlm.server \
  --model mlx-community/ShowUI-2B-bf16-4bit --port 8791 > /tmp/showui-server.log 2>&1 &
```

Health checks: `curl :PORT/health` on each. Judge backend selected by
`APPLEDIVE_D1_URL` env (`native`→:8096, `gguf`→:8095) or `--judge` flag.
First model call per server after restart pays a recompile (~30s/shape for
VL/systemone since coreai-cache was cleared).

## Running benchmarks

```bash
cd ~/Projects/appledive/benchmarks
# text brain (AX/tool-call loop)
python3 local_brain.py --task T5 --judge native --transcript t.jsonl
# VLM actors A/B (whole-loop: screenshot→action→exec→d1 judge)
python3 agent_vlm_brain.py --actor showui      --task W1,W2,W3 --judge native
python3 agent_vlm_brain.py --actor computeruse --task W1,W2,W3 --judge native
```

## Open questions (where a pivot could go)

1. **useModel default**: VLM leg of `locate` is opt-in (`model:true`). For
   local agents with no other eyes it should probably be default-on.
2. **Judge false-positives hard-end episodes**: judge_done → grade fails →
   task ends FAIL without actor continuing. Grade is ground truth; a rejected
   done-claim should feed back and continue (bounded by cap). Seen on W2.
3. **Model consolidation** (stated goal — fewer resident models): floor is
   d1 + ONE generative model. Open: can ShowUI+d1 cover most real workflows,
   with text-LLM loaded on-demand only for planning? A/B will tell.
4. **Long-horizon planning is unsolved**: neither 2B actor plans sequences.
   Options: bigger agent-VLM (UI-TARS-7B class), text-LLM planner → actor
   executor hybrid, or scope to short-horizon tasks.
5. **Typing is unsupported** in VLM actor paths (needs ref-based `type` or
   pixel text injection) — blocks TextEdit-style tasks for ShowUI/LFM3-VL.
6. OCR leg: ~18% coverage is structural (text-only); ±20pt coord drift
   between calls needs a stability check before trusting OCR-derived clicks.

## Files that matter

- `benchmarks/agent_vlm_brain.py` — A/B harness, `--actor showui|computeruse`,
  canonical action contract (click/key/done/unsupported)
- `benchmarks/local_brain.py` — text-brain driver, TASKS T1-T5 + W1-W3,
  JUDGE_QUESTIONS (per-task perceptual judge phrasing — load-bearing)
- `benchmarks/vl_brain.py` — older VL loop (has known gaps; agent_vlm_brain
  supersedes it for A/B work)
- `benchmarks/transcripts/*.jsonl` — full episode logs
- `benchmarks/HANDOFF.md` — this file
- `Sources/appledive/Locate.swift` — the AX→OCR→VLM cascade
- `Sources/appledive/Tools.swift` — judge tool (vision-capable via `images`)
- `benchmarks/noax/` — NoAXApp fixture (source + prebuilt arm64 binary +
  app.html) and the agy audit output (`agy_audit_out.txt`, `audit_prompt.md`).
  Rebuild if needed: `swiftc -O benchmarks/noax/NoAXApp.swift -o benchmarks/noax/NoAXApp`
