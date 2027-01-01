#!/usr/bin/env python3
"""Cloud-brain benchmark: agy (Antigravity CLI) drives appledive on W-tasks.

Architecture: agy owns the agent loop — it perceives via appledive MCP
tools (APPLEDIVE_CLOUD=1: zero local models), decides with its own
frontier model, and acts headless. This driver owns the episode shell:
setup, one `agy --print --output-format stream-json` per task, stream
events captured as turns, deterministic grading (same grade functions as
local_brain), SkyCUA-shaped JSONL output.

Terminal semantics mirror SkyCUA's ActionPlan.terminal: finished |
infeasible | needs_user | cap | error — parsed from agy's VERDICT line,
falling back to the stream-json result status.

Step counting is authoritative from appledive's audit log: every mutating
tool call agy makes lands there with agent=antigravity-client, so steps =
new audit records during the episode window.

Usage:
  python3 cloud_brain.py --task W1,W2,W3 [--model M] [--effort E]
      [--timeout 300] [--transcript path.jsonl] [--bin /path/to/appledive]
"""
import argparse
import json
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from loop_driver import MCP  # noqa: E402
from local_brain import TASKS  # noqa: E402  (name, goal, app, setup, grade)

W_TASKS = {k: v for k, v in TASKS.items() if k.startswith("W")}
AUDIT_LOG = os.path.expanduser("~/.local/state/appledive/audit.jsonl")
RELEASE_BIN = os.path.expanduser(
    "~/Projects/appledive/.build/release/appledive")
GRADER_AGENT_NAMES = {"loop-driver", "cloud-brain"}

PROMPT_TEMPLATE = """\
You are completing a GUI task on macOS through the appledive MCP tools.

Task: {goal}

Tools (appledive MCP server — call them via call_mcp_tool):
- Perception: state (cheap one-call read: focused window, OCR text,
  interactive elements with @refs, screen changed/unchanged),
  snapshot/find (full AX tree / search, returns @refs), look (screenshot
  image — you ground pixels yourself), ocr (all visible text + boxes).
- Action: click (ref preferred; or app+target; or app+x,y window points),
  type (ref only), press (key combos scoped to app), scroll, set_value,
  select, toggle, batch (several agent-desktop commands in one call),
  open, wait, window, clipboard.
- Every mutation result includes a `verify:` line — read it before the
  next step.

Rules:
- Do ALL GUI interaction through appledive. It is headless: it never
  moves the user's cursor, focus, or keyboard. Do not use your own
  computer/browser/desktop tools for this task.
- Prefer element refs from snapshot/find over pixel coordinates.
- `batch` can run a planned sequence in one call when the steps are
  independent of intermediate results.
- Budget: at most 15 actions. If the task is impossible or blocked, stop.
- BEFORE finishing, take a fresh `state` (or `look` if pixels matter)
  and confirm the goal is visibly achieved. Do not finish on assumption.
- When done — or if the task proves impossible — end your reply with a
  final line exactly of the form:
  VERDICT: {{"status":"finished|infeasible|needs_user","summary":"..."}}
"""


class Grader:
    """Minimal appledive MCP bridge for setup/grade — exposes the
    .call()/.state_raw() surface local_brain's task functions expect."""

    def __init__(self, bin_path):
        self.mcp = MCP([bin_path, "mcp"])

    def call(self, tool, args):
        return self.mcp.call(tool, args)

    def state_raw(self, app, max_lines=40, max_elements=40):
        res = self.mcp.call("state", {"app": app, "maxLines": max_lines,
                                      "maxElements": max_elements})
        return res.get("text", "") if isinstance(res, dict) else str(res)

    def close(self):
        self.mcp.close()


def audit_offset():
    """Byte offset into appledive's audit log — episode step counting."""
    try:
        return os.path.getsize(AUDIT_LOG)
    except OSError:
        return 0


def audit_actions_since(offset):
    """New audit records after `offset`, minus this driver's own grader
    calls — whatever client name agy reports, its mutations land here."""
    try:
        with open(AUDIT_LOG, "rb") as f:
            f.seek(offset)
            blob = f.read().decode("utf-8", "replace")
    except OSError:
        return []
    out = []
    for line in blob.splitlines():
        try:
            rec = json.loads(line)
        except json.JSONDecodeError:
            continue
        if rec.get("agent") not in GRADER_AGENT_NAMES:
            out.append(rec)
    return out


def collect_turns(events):
    """Squash stream-json events into SkyCUA-ish turn records."""
    turns = []
    for ev in events:
        et = ev.get("event")
        if et == "step_update":
            su = ev.get("step_update", {})
            if su.get("state") == "DONE":
                turns.append({
                    "index": su.get("step_index"),
                    "type": su.get("step_type"),
                    "text": (su.get("text_delta") or "")[:500],
                    "duration_s": su.get("duration_seconds"),
                    "usage": su.get("usage"),
                })
        elif et == "result":
            turns.append({"index": -1, "type": "result",
                          "status": ev.get("result", {}).get("status"),
                          "response": (ev.get("result", {})
                                       .get("response") or "")[:2000],
                          "num_turns": ev.get("result", {}).get("num_turns"),
                          "usage": ev.get("result", {}).get("usage"),
                          "duration_s": ev.get("result", {})
                          .get("duration_seconds")})
    return turns


def parse_verdict(events):
    """Find VERDICT: {...} in the final result response or last agent text."""
    for ev in reversed(events):
        if ev.get("event") != "result":
            continue
        resp = ev.get("result", {}).get("response") or ""
        idx = resp.rfind("VERDICT:")
        if idx >= 0:
            blob = resp[idx + len("VERDICT:"):].strip()
            blob = blob[blob.find("{"):blob.rfind("}") + 1] \
                if "{" in blob else ""
            try:
                v = json.loads(blob)
                if v.get("status") in ("finished", "infeasible",
                                       "needs_user"):
                    return v
            except json.JSONDecodeError:
                pass
    return None


def run_agy(goal, timeout, model=None, effort=None, scratch=None):
    """One agy episode. Returns (events, wall_seconds, timed_out)."""
    workdir = scratch or "/tmp/agy_bench"
    os.makedirs(workdir, exist_ok=True)
    cmd = ["agy", "--print", PROMPT_TEMPLATE.format(goal=goal),
           "--output-format", "stream-json",
           "--dangerously-skip-permissions",
           "--print-timeout", f"{timeout}s"]
    if model:
        cmd += ["--model", model]
    if effort:
        cmd += ["--effort", effort]
    t0 = time.time()
    timed_out = False
    try:
        proc = subprocess.run(
            cmd, cwd=workdir, capture_output=True, text=True,
            timeout=timeout + 60)
        out = proc.stdout
    except subprocess.TimeoutExpired as e:
        timed_out = True
        out = (e.stdout or b"").decode("utf-8", "replace") \
            if isinstance(e.stdout, bytes) else (e.stdout or "")
    events = []
    for line in out.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            events.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    return events, time.time() - t0, timed_out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--task", action="append", choices=sorted(W_TASKS),
                    help="W-task id; repeatable (default: all W)")
    ap.add_argument("--transcript",
                    default="benchmarks/transcripts/cloud_brain.jsonl")
    ap.add_argument("--model", default="gemini-4-hydrogen-medium",
                    help="agy --model (default: light tier)")
    ap.add_argument("--effort", default=None,
                    choices=["none", "low", "medium", "high", "xhigh", "max"])
    ap.add_argument("--timeout", type=int, default=300,
                    help="agy --print-timeout seconds per task")
    ap.add_argument("--bin", default=RELEASE_BIN)
    args = ap.parse_args()

    ids = args.task or sorted(W_TASKS)
    os.environ["APPLEDIVE_CLOUD"] = "1"
    g = Grader(args.bin)
    transcript = os.path.abspath(args.transcript)
    os.makedirs(os.path.dirname(transcript), exist_ok=True)
    tf = open(transcript, "a", buffering=1)

    def log(entry):
        entry["t"] = round(time.time(), 3)
        tf.write(json.dumps(entry, ensure_ascii=False) + "\n")

    log({"kind": "session_start", "brain": "agy", "model": args.model,
         "effort": args.effort, "timeout": args.timeout,
         "cloud": True})

    results = []
    try:
        for tid in ids:
            name, goal, app, setup, grade = W_TASKS[tid]
            scratch = f"/tmp/agy_bench_{tid.lower()}"
            log({"kind": "task_start", "task": tid, "goal": goal})
            if setup:
                setup(g)
            offset = audit_offset()
            events, wall, timed_out = run_agy(
                goal, args.timeout, args.model, args.effort, scratch)
            actions = audit_actions_since(offset)
            turns = collect_turns(events)
            verdict = parse_verdict(events)
            grade_ok, grade_note = grade(g, app)

            if verdict:
                stop = verdict["status"]
            elif timed_out:
                stop = "cap"
            else:
                last = next((e for e in reversed(events)
                             if e.get("event") == "result"), {})
                status = last.get("result", {}).get("status", "")
                stop = {"SUCCESS": "finished", "ERROR": "error"}.get(
                    status, "error" if status else "cap")
                # SUCCESS without a verdict still needs the grade — agy may
                # have finished without emitting the line.
                if stop == "finished" and not verdict:
                    stop = "finished" if grade_ok else "finished_unverified"

            result = {
                "task": tid,
                "success": bool(grade_ok),
                "stop_reason": stop,
                "verdict": verdict,
                "steps": len(actions),
                "actions": [{"tool": a.get("tool"),
                             "app": a.get("app"),
                             "detail": a.get("detail"),
                             "outcome": a.get("outcome")}
                            for a in actions],
                "turns": turns,
                "seconds": round(wall, 1),
                "timed_out": timed_out,
                "grade": grade_note,
            }
            results.append(result)
            log({"kind": "task_end", **result})
            print(f"{tid}: {'PASS' if result['success'] else 'FAIL'} "
                  f"stop={stop} steps={result['steps']} "
                  f"turns={len(turns)} {wall:.0f}s grade={grade_note}")
    finally:
        log({"kind": "session_end"})
        tf.close()
        g.close()

    npass = sum(1 for r in results if r["success"])
    print(f"\nscore: {npass}/{len(results)}")
    sys.exit(0 if npass == len(results) else 1)


if __name__ == "__main__":
    main()
