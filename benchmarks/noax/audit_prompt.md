You are auditing a local-first macOS agent stack. READ-ONLY audit — do not modify any files. Produce a written findings report.

# System context

Two repos:
- `/Users/shlomokabareti/Projects/appledive` — Swift MCP server "appledive" exposing ~37 desktop-automation primitives (AX tree, OCR, screenshots, click/type, plus `judge` and `decide` decision tools) plus `benchmarks/` Python drivers.
- `/Users/shlomokabareti/Projects/coreai-models` — model export library + Swift servers: `llm-server` (chat/VLM inference), `systemone-runner` (d1-2B decision model at /v1/systemone).

Running services:
- :8096 systemone-runner serving d1-2B (vision-native decision model, LFM3-VL post-trained; /v1/systemone accepts state text + images[], returns calibrated probabilities for noul/choice/score questions in ONE forward pass)
- :8095 llama.cpp GGUF d1-2B (same endpoint, reference)
- :8097 llm-server LFM3-1.7B f16 (text brain: tool_calls, json_schema, reasoning_effort)
- :8790 llm-server LFM3-VL-2B-ComputerUse int4 (vision grounder: screenshot → coords/action; VERIFIED it also emits native tool_calls)

Architecture under test: text brain (1.7B) emits intent → appledive resolves/acts (AX→OCR→VLM cascade) → d1 judge verifies done/stuck each step → escalate when stuck.

# What was just changed (uncommitted)

`benchmarks/local_brain.py`:
1. Deleted a hand-rolled `Judge` class that POSTed text-only to /v1/systemone; now calls appledive's native `judge` MCP tool which attaches the app screenshot (`app` arg → images[]) so the vision judge sees pixels + state.
2. Fixed `_prob()` — it never read the `"noul"`/`"confidence"` answer keys, so judge probabilities were ALWAYS 0.000 (judge was silently dead all along).
3. `stuck` escalation gated to step>=3 + rephrased (was false-firing at step 1 on AX-empty surfaces).
4. `judge_ask()` falls back to text-only if screenshot fails.

# Measured findings you should incorporate

- d1 vision judge DISCRIMINATES on perceptual questions: "does the window show CORRECT?" → 0.98 done / 0.13 not-done; "does it show confirmation the last action was correct?" → 0.98/0.13.
- d1 FAILS on abstract completion questions: "is the task fully complete — goal state achieved?" → 0.06 even when CORRECT is visibly on screen; choice/score formats also fail (~0.03-0.5). Perception good, goal-inference weak. Question phrasing + noul criteria are load-bearing.
- LFM3-1.7B brain: clean trajectories on simple tasks but cannot reliably name AX elements (invents "Number1" instead of reading button "1"); 4bit vs f16 same score, f16 cleaner tool calls.
- LFM3-VL-2B-ComputerUse: pixel-grounds dead-on ~3s but is a grounding specialist, not an orchestrator (can't judge done in a loop).
- Capture.screenshot windowId bug was fixed (dead OCR/VLM cascade revived).

# Your audit tasks

1. **Primitive coverage audit** — read `Sources/appledive/Tools.swift` (all ~37 tools) and `benchmarks/local_brain.py`. List: (a) primitives the benchmark/driver does NOT use that it should (e.g. `decide`, `inspect`, `window`, `focus`, `surfaces`, `notifications`, `system_surface`, `policy`, `look`, `ocr`, `displays`, `clipboard`, `set_expanded`, `scroll_to`, `quit`); (b) places where local_brain.py hand-rolls something a primitive already does better; (c) primitives whose power is under-used (parameters never passed).
2. **Judge wiring review** — is routing judge through the MCP `judge` tool correct? Check `judge_ask()` for bugs: answer parsing (tool returns "decision: ...\n{json}"), the screenshot-failed fallback, question schema vs what systemone-runner actually accepts (see `coreai-models/swift/Sources/Tools/systemone-runner/SystemOnePrompt.swift` — only noul/choice/score served; estimate/text/number/date/box/boxes throw "not served yet" — NOTE the appledive tool DESCRIPTION advertises box/boxes anyway: flag that doc bug). Check `criteria` support for noul in SystemOnePrompt.
3. **Question calibration** — given the measured finding (perceptual questions work, abstract completion fails), propose a concrete question strategy for `judge_ask` that generalizes across task types (Calculator display value, text-in-document, visual confirmation). Should the orchestrator generate task-specific verification questions? Look at how `grade()` functions in local_brain.py define success — can judge questions be derived from them?
4. **vl_brain.py review** — it parses free-text JSON actions from the VL; we verified the VL emits native tool_calls. Assess whether switching to the tools API is worth it, and whether vl_brain's done-detection problem is actually a category error (grounding specialist asked to orchestrate).
5. **Escalation path** — the product goal is a router that escalates to cloud agents when local tiers can't cope. Audit what exists for escalation (stuck detection, judge thresholds) and what's missing.
6. **Anything else** — bugs, race conditions, wasted work, violated conventions in the changed files.

Deliverable: a structured findings report — CONFIRMED BUGS (with file:line), MISSED PRIMITIVES (ranked by value), QUESTION-STRATEGY RECOMMENDATION, and a short "do not invent, use existing" list. Be concrete and cite code. Do not modify files.
