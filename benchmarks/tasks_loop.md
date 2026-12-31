# Loop benchmark — appledive state→judge→act with Devin (SWE-2) as brain

Fixed protocol, defined before running:

Each step (cap 15/task):
1. `state {app}` (or `ocr {app}` when pixel text matters)
2. `judge` — questions built from task + observed state:
   - `done`: noul "Is the task complete?"
   - `next`: choice over plausible next actions
   - task-specific checks as needed
3. Follow judge when top confidence ≥ 0.7; otherwise reason directly
   (each override/abstain = one "brain escalation", logged via `note`)
4. Act via click/type/press/open/wait → read `verify:` line
5. End when `done` ≥ 0.7 AND grade passes, or cap hit

Grading is deterministic: `ocr`/`inspect`/`find` at task end.
Transcript: every call logged to benchmarks/transcripts/*.jsonl.

## Tasks

| # | Task | Grade (deterministic) |
|---|------|----------------------|
| T1 | Open Calculator, compute 17 × 24, leave result displayed | OCR shows `408` |
| T2 | TextEdit doc `/tmp/bench_t2.txt`: type `the quick brown fox jumps over the lazy dog` + Return | AX/OCR contains the sentence |
| T3 | Same doc: select-all, replace with `final version` | contains `final version`, not `quick brown fox` |
| T4 | Calculator: compute 999 + 1, then confirm display reads `1000` before finishing | OCR shows `1000`; done only after verify |

All tasks safe: no network, no destructive ops, /tmp files only.
