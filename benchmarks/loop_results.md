# Loop benchmark results — state→judge→act, Devin (SWE-2) as brain

Date: 2026-12-30. Protocol: `tasks_loop.md`. Transcripts: `transcripts/session*.jsonl`.
Driver: `loop_driver.py` (persistent `appledive mcp`, JSONL logging).

## Scoreboard

| Task | Result | Notes |
|------|--------|-------|
| T1 Calculator 17×24=408 | PASS | ~15 clicks; first Calculator instance was a zombie for input (see F1) |
| T2 TextEdit type sentence | PASS | 43 chars + Return, 415ms |
| T3 TextEdit replace all | PASS | via `set_value`; `press cmd+a` refused headless by design |
| T4 Calculator 999+1=1000 | PASS | display verified via AX statictext |

**4/4 tasks passed.**

## d1-2B judge — 6 calls, 9 answers

| Question | Answer | Conf | Correct? |
|----------|--------|------|----------|
| done (pre-work) | 0.21 | low | yes (not done) |
| next | type_17 | 0.52 | yes (argmax) |
| done | 0.937 | high | yes |
| done | 0.000 | high | yes |
| next | type_sentence | 0.994 | yes |
| done | 0.001 | high | yes |
| next | type_replacement | 0.638 | **no** — needed select_all first |
| done | 0.996 | high | yes |
| done | 0.989 | high | yes |

- Argmax correct 8/9. The single miss was multi-step **sequencing**
  (suggested typing before selecting) — and it was the lowest-confidence
  choice answer, so the <0.7 escalate rule caught it. Threshold design works.
- `done` nouls were well-calibrated: ~0.99 when true, ~0.00-0.21 when false.
- Latency: 60-970ms per call, 0 generated tokens.

## Bugs found by running the loop (all fixed in a019bf4)

1. **Desktop.run could hang forever** — `waitUntilExit()` blocks when
   termination races the poll; pipe EOF can be held by grandchildren.
   Replaced with terminationHandler + readabilityHandler. *Critical: a
   verify screenshot wedged a click for >6 min live.*
2. **`open` url/path never worked** — ran `/usr/bin/open` through the
   agent-desktop binary with `--session` appended. Added `Desktop.system`.

## Environment/tooling findings (not bugs, but shape the loop)

- **F1 — stale AX trees**: first Calculator instance exposed keypad buttons
  while in unit-conversion mode; every AXPress was a semantic no-op and
  `verify:` correctly reported "no visible change" 7×. Brain initially
  rationalized the verify warnings away — the signal was right, the
  listener was wrong. Quit+relaunch fixed it. *Lesson: N consecutive
  verify:no-change on different targets = suspect the AX tree, re-snapshot
  or restart the app.*
- **F2 — multi-window apps are second-class**: `snapshot`/`state`/`find`
  take `app` only; TextEdit's 2 windows → AMBIGUOUS_TARGET. Worked around
  via `agent-desktop snapshot --window-id` (same session → refs usable by
  appledive tools). *Gap worth fixing: windowId param on read tools.*
- **F3 — chords are headed-only**: `press cmd+a` refused headless
  ("background_chord") by design. `set_value` is the headless-correct
  replace-text path.
- **F4 — cold `state` ≈ 27s** (Vision OCR model load per process), warm ≈1s.
- **F5 — Calculator display not OCR-reliable**; AX `statictext` via
  `find role=statictext` is the deterministic readback ("408", "1,000").
- Journal streak detector fired correctly on triple "9" clicks.

## What this says about the architecture

The loop held: cheap local reads (`state`/`find`/`inspect`) answered most
questions without the brain; `judge` handled done?-checks at ~0.1-1s for
free; the brain was only needed for sequencing judgment and environment
recovery — which is exactly the escalation profile intended. d1-2B's
weakness showed up precisely where expected (multi-step ordering) and its
confidence flagged it.
