#!/usr/bin/env python3
"""Agent-VLM whole-loop benchmark: ShowUI-2B sees screenshot -> emits next
action -> appledive executes -> d1 judge verifies. Tests whether ONE small
vision model can own the GUI loop (perceive+plan+act) while d1 disposes of
done-claims — vs the specialist stack (text brain + grounder + judge).

ShowUI contract (model card): nav system prompt + action-space + Task +
screenshot -> {'action': ..., 'value': ..., 'position': [x,y]} with
position normalized 0-1 over the image. ANSWER(value='task complete') is
the model's own done signal; d1 judge_done remains the verifier.

Server: mlx_vlm.server OpenAI endpoint (default :8791).

Usage:
  python3 agent_vlm_brain.py --task T5 [--task T1 ...] [--transcript p.jsonl]
      [--vlm http://127.0.0.1:8791] [--judge native] [--cap 15]
"""
import argparse
import ast
import json
import os
import re
import sys
import time
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from loop_driver import MCP, DEFAULT_BIN  # noqa: E402
from local_brain import (Driver, TASKS, JUDGE_URLS,  # noqa: E402
                         _prob, DONE_THRESHOLD, STUCK_THRESHOLD,
                         JUDGE_QUESTIONS)
from vl_brain import VLScreenshot  # noqa: E402

VLM_DEFAULT = "http://127.0.0.1:8791"
VLM_MODEL = "mlx-community/ShowUI-2B-bf16-4bit"

NAV_SYSTEM = """You are an assistant trained to navigate the {_APP} screen.
Given a task instruction, a screen observation, and an action history sequence,
output the next action and wait for the next observation.
Here is the action space:
{_ACTION_SPACE}
"""

NAV_FORMAT = """
Format the action as a dictionary with the following keys:
{'action': 'ACTION_TYPE', 'value': 'element', 'position': [x,y]}

If value or position is not applicable, set it as `None`.
Position might be [[x1,y1], [x2,y2]] if the action requires a start and end position.
Position represents the relative coordinates on the screenshot and should be scaled to a range of 0-1.
"""

WEB_ACTIONS = """
1. `CLICK`: Click on an element, value is not applicable and the position [x,y] is required.
2. `INPUT`: Type a string into an element, value is a string to type and the position [x,y] is required.
3. `SELECT`: Select a value for an element, value is not applicable and the position [x,y] is required.
4. `HOVER`: Hover on an element, value is not applicable and the position [x,y] is required.
5. `ANSWER`: Answer the question, value is the answer and the position is not applicable.
6. `ENTER`: Enter operation, value and position are not applicable.
7. `SCROLL`: Scroll the screen, value is the direction to scroll and the position is not applicable.
8. `SELECT_TEXT`: Select some text content, value is not applicable and position [[x1,y1], [x2,y2]] is the start and end position of the select operation.
9. `COPY`: Copy the text, value is the text to copy and the position is not applicable.
"""

SYSTEM_PROMPT = (NAV_SYSTEM.format(_APP="desktop",
                                   _ACTION_SPACE=WEB_ACTIONS) + NAV_FORMAT)


class ShowUIBrain:
    """One VLM turn: screenshot + task + history -> action dict."""

    def __init__(self, base):
        self.url = base.rstrip("/") + "/v1/chat/completions"
        self.calls = 0
        self.tokens = 0
        self.latency = 0.0

    def act(self, goal, shot, history):
        hist = "\n".join(
            f"- {h['action']} -> {h['result'][:100]}" for h in history[-4:])
        prompt = (f"Task: {goal}\n\n"
                  + (f"Action history:\n{hist}\n\n" if hist else ""))
        import base64
        img_b64 = base64.b64encode(shot["png"]).decode()
        body = {
            "model": VLM_MODEL,
            "messages": [{"role": "user", "content": [
                {"type": "text", "text": SYSTEM_PROMPT},
                {"type": "text", "text": prompt},
                {"type": "image_url",
                 "image_url": {"url": "data:image/png;base64," + img_b64}}]}],
            "max_tokens": 200, "temperature": 0,
        }
        req = urllib.request.Request(
            self.url, data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json"})
        t0 = time.time()
        try:
            with urllib.request.urlopen(req, timeout=240) as resp:
                r = json.loads(resp.read())
        except Exception as e:
            return {"action": "error", "reason": str(e)[:200]}, time.time() - t0
        dt = time.time() - t0
        self.calls += 1
        self.latency += dt
        self.tokens += r.get("usage", {}).get("completion_tokens", 0)
        text = (r["choices"][0]["message"].get("content") or "").strip()
        # ShowUI emits a python-dict literal; fall back to JSON-ish parse.
        try:
            act = ast.literal_eval(text)
        except (ValueError, SyntaxError):
            m = re.search(r"\{.*\}", text, re.S)
            try:
                act = json.loads(m.group(0)) if m else {"action": "parse_fail",
                                                         "raw": text[:200]}
            except json.JSONDecodeError:
                act = {"action": "parse_fail", "raw": text[:200]}
        if not isinstance(act, dict):
            act = {"action": "parse_fail", "raw": str(act)[:200]}
        return act, dt


def run_task(driver, shots, vlm, task, cap):
    name, goal, app, setup, grade = task
    result = {"task": name, "success": False, "steps": 0,
              "escalations": [], "end": "cap"}
    driver.note(f"=== TASK {name} (agent-VLM): {goal}")
    if setup:
        setup(driver)
    Driver._activate(app)
    obs_raw = driver.state_raw(app)
    history = []
    for step in range(1, cap + 1):
        result["steps"] = step
        jt0 = time.time()
        answers = driver.judge_ask(goal, obs_raw, app,
                                   JUDGE_QUESTIONS.get(name))
        jdt = time.time() - jt0
        done_p = _prob(answers, "done")
        stuck_p = _prob(answers, "stuck")
        driver.note(f"step {step}: judge done={done_p:.3f} "
                    f"stuck={stuck_p:.3f} ({jdt * 1000:.0f}ms)")
        if done_p >= DONE_THRESHOLD:
            ok, note = grade(driver, app)
            result.update(success=bool(ok), end="judge_done", grade=note)
            break
        if step >= 3 and stuck_p >= STUCK_THRESHOLD:
            result["escalations"].append(
                f"step {step}: judge stuck={stuck_p:.2f}")
            result["end"] = "escalated_stuck"
            break
        shot = shots.grab(app)
        if shot is None:
            driver.note(f"step {step}: screenshot failed")
            history.append({"action": "screenshot_fail",
                            "result": "no image"})
            continue
        act, vdt = vlm.act(goal, shot, history)
        driver.note(f"step {step}: vlm {json.dumps(act)[:140]} ({vdt:.1f}s)")
        tool, targs, outcome = "skipped", {}, ""
        a = str(act.get("action") or "").upper()
        pos = act.get("position")
        if pos and isinstance(pos, list) and pos and isinstance(pos[0], (int, float)):
            # normalized 0-1 over image -> window-relative points
            wx = round(float(pos[0]) * shot["win_w"], 1)
            wy = round(float(pos[1]) * shot["win_h"], 1)
        else:
            wx = wy = None
        if a == "CLICK" and wx is not None:
            tool, targs = "click", {"app": app, "x": wx, "y": wy}
        elif a == "ENTER":
            Driver._activate(app)
            tool, targs = "press", {"combo": "return", "app": app}
        elif a == "ANSWER":
            ok, note = grade(driver, app)
            result.update(success=bool(ok), end="vlm_done",
                          grade=note, reason=str(act.get("value"))[:120])
            break
        elif a in ("PARSE_FAIL", "ERROR"):
            outcome = f"vlm {a}: {act.get('raw') or act.get('reason','')}"
        else:
            outcome = f"unmapped action {a!r} pos={pos}"
        if tool != "skipped":
            if tool == "click":
                Driver._activate(app)
            res = driver.call(tool, targs)
            outcome = (res.get("text", str(res))[:200]
                       if isinstance(res, dict) else str(res)[:200])
            driver._log({"kind": "vlm_exec", "tool": tool,
                         "args": targs, "result": res})
        history.append({"action": json.dumps(act)[:120],
                        "result": outcome})
        obs_raw = driver.state_raw(app)
    else:
        result["end"] = "cap"
    ok, note = grade(driver, app)
    result["final_grade"] = note
    if result["end"] == "cap":
        result["success"] = bool(ok)
    driver.note(f"=== TASK {name} END success={result['success']} "
                f"end={result['end']} steps={result['steps']}")
    return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--task", action="append", choices=sorted(TASKS))
    ap.add_argument("--transcript",
                    default="benchmarks/transcripts/agent_vlm.jsonl")
    ap.add_argument("--vlm", default=VLM_DEFAULT)
    ap.add_argument("--judge", choices=sorted(JUDGE_URLS), default="native")
    ap.add_argument("--cap", type=int, default=15)
    ap.add_argument("--bin", default=DEFAULT_BIN)
    args = ap.parse_args()

    ids = args.task or sorted(TASKS)
    d = Driver(args.transcript, VLM_DEFAULT, args.judge, args.cap, args.bin)
    # Driver wants a brain_base for Brain(); point it at the VLM server —
    # unused since run_task drives vlm.act directly, but keeps Driver happy.
    shots = VLScreenshot(d.mcp)
    vlm = ShowUIBrain(args.vlm)
    results = []
    try:
        for tid in ids:
            results.append(run_task(d, shots, vlm, TASKS[tid], args.cap))
    finally:
        d.close()

    print("\n===== RESULTS =====")
    for r in results:
        print(f"{r['task']}: {'PASS' if r['success'] else 'FAIL'} "
              f"end={r['end']} steps={r['steps']} "
              f"vlm_tok={vlm.tokens} judge_calls={d.judge_calls} "
              f"escalations={r['escalations']}")
    npass = sum(1 for r in results if r["success"])
    print(f"score: {npass}/{len(results)}")
    sys.exit(0 if npass == len(results) else 1)


if __name__ == "__main__":
    main()
