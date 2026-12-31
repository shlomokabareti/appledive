#!/usr/bin/env python3
"""Seeing-brain benchmark: LFM3-VL-2B-ComputerUse as the agent.

Unlike local_brain.py (text brain + AX state), this loop feeds the VL a
window screenshot each step and parses its structured action. Grounding and
planning are the same model — the "omni" consolidation candidate.

Coords: VL emits 0-1000 normalized over the CoreAI padded-1024 canvas;
unpadCanvas maps back to image px, then image px -> window points via the
scale `look` reports. Clicks go through appledive `click` app+x+y.

Usage:
  python3 vl_brain.py --task T5 [--task T1 ...] [--transcript path.jsonl]
      [--vl http://127.0.0.1:8790] [--cap 15]
"""
import argparse
import base64
import json
import os
import re
import sys
import time
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from loop_driver import MCP, DEFAULT_BIN  # noqa: E402
from local_brain import (Driver, TASKS, JUDGE_URLS, _prob,  # noqa: E402
                         DONE_THRESHOLD, STUCK_THRESHOLD)

VL_DEFAULT = "http://127.0.0.1:8790"
VL_MODEL = "lfm3_vl_coreai"

INSTRUCTIONS = (
    "You are a GUI agent controlling a macOS application. Each turn you get "
    "a screenshot of the target window and the task goal. FIRST check whether "
    "the task is already complete — if the screen shows a success indication "
    "(e.g. a CORRECT/SUCCESS/done message, or the goal state is visibly "
    "achieved), reply {\"action\":\"done\",\"reason\":\"...\"} immediately.\n"
    "Otherwise reply with ONLY a JSON object, one action per turn:\n"
    '{"action":"click","x":<0-1000>,"y":<0-1000>} — click at normalized coords\n'
    '{"action":"key","key":"<key>"} — press a key (return, escape, tab, '
    'delete, arrows, letters)\n'
    '{"action":"type","text":"<string>"} — type text into the focused field\n'
    '{"action":"done","reason":"<why>"} — task complete\n'
    'Coordinates are 0-1000 normalized over the image. Do not explain.'
)


def unpad_canvas(nx, ny, w, h):
    """Mirror of Grounder.unpadCanvas: 0-1000 over padded 1024 canvas ->
    image pixel coords."""
    canvas = 1024.0
    scale = min(canvas / w, canvas / h)
    nw = max(1.0, w * scale)
    nh = max(1.0, h * scale)
    ox = (canvas - nw) / 2
    oy = (canvas - nh) / 2
    cx = nx / 1000.0 * canvas
    cy = ny / 1000.0 * canvas
    fx = min(max((cx - ox) / nw, 0.0), 1.0)
    fy = min(max((cy - oy) / nh, 0.0), 1.0)
    return fx * w, fy * h


class VLScreenshot:
    """Window screenshot via appledive `look` — returns PNG bytes + geometry."""

    def __init__(self, mcp):
        self.mcp = mcp

    def grab(self, app):
        resp = self.mcp._request("tools/call", {
            "name": "look", "arguments": {"app": app, "maxSide": 1024}})
        content = resp.get("result", {}).get("content", [])
        png_b64 = None
        note = ""
        for c in content:
            if c.get("type") == "image":
                png_b64 = c.get("data")
            elif c.get("type") == "text":
                note += c.get("text", "") + "\n"
        if not png_b64:
            return None
        m = re.search(r"image: (\d+)x(\d+) px", note)
        b = re.search(r"window bounds: ([\d.]+)x([\d.]+) pt", note)
        if not (m and b):
            return None
        return {
            "png": base64.b64decode(png_b64),
            "img_w": int(m.group(1)), "img_h": int(m.group(2)),
            "win_w": float(b.group(1)), "win_h": float(b.group(2)),
        }


class VLBrain:
    def __init__(self, base):
        self.base = base.rstrip("/")

    def act(self, goal, shot, history):
        """One VL turn. Returns (action_dict, elapsed_s)."""
        hist = "\n".join(
            f"- {h['action']} -> {h['result'][:120]}" for h in history[-4:])
        prompt = (f"Task: {goal}\n\n{INSTRUCTIONS}\n\n"
                  + (f"Recent actions:\n{hist}\n\n" if hist else "")
                  + "Next action:")
        img_b64 = base64.b64encode(shot["png"]).decode()
        body = {
            "model": VL_MODEL,
            "messages": [{"role": "user", "content": [
                {"type": "text", "text": prompt},
                {"type": "image_url", "image_url": {
                    "url": "data:image/png;base64," + img_b64}},
            ]}],
            "max_tokens": 900, "temperature": 0, "stream": False,
            "reasoning_effort": "low",
        }
        req = urllib.request.Request(
            self.base + "/v1/chat/completions",
            data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json"})
        t0 = time.time()
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                d = json.loads(r.read())
        except Exception as e:
            return {"action": "error", "reason": str(e)}, time.time() - t0
        dt = time.time() - t0
        msg = d["choices"][0]["message"]
        text = (msg.get("content") or "").strip()
        if not text:
            # Reasoning model: thinking can consume the whole budget and
            # leave content empty — the action JSON sometimes lands in
            # reasoning_content instead.
            text = (msg.get("reasoning_content") or "").strip()
        # The VL sometimes wraps JSON in prose or code fences — extract it.
        m = re.search(r"\{[^{}]*\"action\"[^{}]*\}", text, re.S)
        if m:
            text = m.group(0)
        try:
            act = json.loads(text)
        except json.JSONDecodeError:
            act = {"action": "parse_fail", "raw": text[:200]}
        return act, dt


def run_task_vl(driver, vl, shots, task, cap):
    name, goal, app, setup, grade = task
    result = {"task": name, "success": False, "steps": 0,
              "escalations": [], "end": "cap"}
    driver.note(f"=== TASK {name} (VL brain): {goal}")
    if setup:
        setup(driver)
    # Pixel clicks need the target frontmost (AppKit delivers mouseDown
    # only to the key window). Process name == app name for our test apps.
    if app:
        import subprocess
        subprocess.run([
            "osascript", "-e",
            f'tell application "System Events" to set frontmost of '
            f'(first process whose name is "{app}") to true'],
            capture_output=True)
        time.sleep(0.5)
    obs_raw = driver.state_raw(app)
    history = []
    for step in range(1, cap + 1):
        result["steps"] = step
        answers, jdt = driver.judge.ask(goal, obs_raw)
        done_p = _prob(answers, "done")
        stuck_p = _prob(answers, "stuck")
        driver.note(f"step {step}: judge done={done_p:.3f} "
                    f"stuck={stuck_p:.3f} ({jdt * 1000:.0f}ms)")
        if done_p >= DONE_THRESHOLD:
            ok, note = grade(driver, app)
            result.update(success=bool(ok), end="judge_done", grade=note)
            break
        if stuck_p >= STUCK_THRESHOLD:
            result["escalations"].append(
                f"step {step}: judge stuck={stuck_p:.2f}")
            result["end"] = "escalated_stuck"
            break
        shot = shots.grab(app)
        if shot is None:
            driver.note(f"step {step}: screenshot failed")
            history.append({"action": "screenshot_fail", "result": "no image"})
            continue
        act, vdt = vl.act(goal, shot, history)
        driver.note(f"step {step}: vl {json.dumps(act)[:140]} ({vdt:.1f}s)")
        # Map VL action to appledive calls.
        tool, targs, outcome = "skipped", {}, ""
        a = act.get("action")
        if a == "click":
            nx, ny = float(act.get("x", 500)), float(act.get("y", 500))
            px, py = unpad_canvas(nx, ny, shot["img_w"], shot["img_h"])
            # image px -> window-relative points
            wx = px * shot["win_w"] / shot["img_w"]
            wy = py * shot["win_h"] / shot["img_h"]
            targs = {"app": app, "x": round(wx, 1), "y": round(wy, 1)}
            tool = "click"
        elif a == "key":
            targs = {"combo": str(act.get("key", "return")), "app": app}
            tool = "press"
        elif a == "type":
            # Needs a focused field — click nothing, type goes to focus.
            targs = {"app": app, "text": str(act.get("text", ""))}
            tool = "type_bare"
        elif a == "done":
            ok, note = grade(driver, app)
            result.update(success=bool(ok), end="vl_done",
                          grade=note, reason=act.get("reason", ""))
            break
        elif a in ("parse_fail", "error"):
            outcome = f"vl {a}: {act.get('raw') or act.get('reason','')}"
        else:
            outcome = f"unknown action {a!r}"
        if tool != "skipped":
            if tool == "click":
                # Pixel clicks need the target frontmost — re-assert per
                # click (frontmost decays when the user lives in another app).
                import subprocess
                subprocess.run([
                    "osascript", "-e",
                    f'tell application "System Events" to set frontmost of '
                    f'(first process whose name is "{app}") to true'],
                    capture_output=True)
                time.sleep(0.3)
                res = driver.call("click", targs)
            elif tool == "press":
                res = driver.call("press", targs)
            elif tool == "type_bare":
                # appledive `type` requires a ref — fall back to agent-desktop
                # keystroke injection via press? For v1 treat as unsupported.
                res = {"text": "type_bare unsupported in vl_brain v1",
                       "isError": True}
            else:
                res = {"skipped": tool}
            outcome = res.get("text", str(res))[:200] if isinstance(res, dict) else str(res)[:200]
            driver._log({"kind": "vl_exec", "tool": tool, "args": targs,
                         "result": res})
        history.append({"action": json.dumps(act)[:100], "result": outcome})
        obs_raw = driver.state_raw(app, max_lines=20, max_elements=20)
    result["brain_tokens"] = 0
    return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--task", action="append", choices=sorted(TASKS))
    ap.add_argument("--transcript",
                    default="benchmarks/transcripts/vl_brain.jsonl")
    ap.add_argument("--vl", default=VL_DEFAULT)
    ap.add_argument("--judge", choices=sorted(JUDGE_URLS), default="native")
    ap.add_argument("--cap", type=int, default=15)
    ap.add_argument("--brain", default="vl", help="unused; Driver requires one")
    ap.add_argument("--bin", default=DEFAULT_BIN)
    args = ap.parse_args()

    ids = args.task or sorted(TASKS)
    d = Driver(args.transcript, args.brain, args.judge, args.cap, args.bin)
    vl = VLBrain(args.vl)
    shots = VLScreenshot(d.mcp)
    results = []
    try:
        for tid in ids:
            results.append(run_task_vl(d, vl, shots, TASKS[tid], args.cap))
    finally:
        d.close()

    print("\n===== RESULTS (VL brain) =====")
    score = 0
    for r in results:
        score += int(r["success"])
        print(f"{r['task']}: {'PASS' if r['success'] else 'FAIL'} "
              f"end={r['end']} steps={r['steps']} "
              f"escalations={r['escalations']}")
    print(f"score: {score}/{len(results)}")


if __name__ == "__main__":
    main()
