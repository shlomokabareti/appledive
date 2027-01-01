#!/usr/bin/env python3
"""Local-brain loop benchmark: LFM3-1.7B proposes, appledive acts, d1-2B judges.

Same protocol as tasks_loop.md (state -> judge -> act, cap 15) but the brain
is the local LFM3-1.7B chat model and the judge is d1-2B — asked through
appledive's native `judge` tool, which attaches the app screenshot so the
vision-native judge sees pixels + state text in one forward pass. Two judge
backends (APPLEDIVE_D1_URL): `native` -> systemone-runner :8096,
`gguf` -> llama.cpp :8095.

Every orchestration event and every tool call lands in one JSONL transcript.

Usage:
  python3 local_brain.py --task T1 [--task T2 ...] [--transcript path.jsonl]
      [--brain http://127.0.0.1:8098] [--judge native|gguf] [--cap 15]
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from loop_driver import MCP, DEFAULT_BIN  # noqa: E402

BRAIN_DEFAULT = "http://127.0.0.1:8097"  # LFM3-1.7B f16 (8098 = 4bit)
JUDGE_URLS = {"native": "http://127.0.0.1:8096", "gguf": "http://127.0.0.1:8095"}
DONE_THRESHOLD = 0.7
STUCK_THRESHOLD = 0.6
REPEAT_LIMIT = 3

# Actions exposed to the brain as native function tools. Native tool_calls
# decode cleanly where action-JSON text mode fixates (verified: schema-mode
# loops emitted `type` for 15 straight steps; tool mode picks `click`).
TOOLS = [
    {"type": "function", "function": {
        "name": "click",
        "description": "Press a UI element. Calculator digits/operators are "
                       "buttons named 0-9, Add, Subtract, Multiply, Divide, Equals.",
        "parameters": {"type": "object", "properties": {
            "app": {"type": "string"},
            "target": {"type": "string",
                       "description": "element name or description"}},
            "required": ["target"]}}},
    {"type": "function", "function": {
        "name": "type",
        "description": "Type text into an editable text field only (documents, "
                       "search boxes). Never for buttons.",
        "parameters": {"type": "object", "properties": {
            "app": {"type": "string"},
            "target": {"type": "string"},
            "text": {"type": "string"}},
            "required": ["text"]}}},
    {"type": "function", "function": {
        "name": "press",
        "description": "Press a key combo, e.g. return, escape, cmd+a",
        "parameters": {"type": "object", "properties": {
            "app": {"type": "string"},
            "combo": {"type": "string"}},
            "required": ["combo"]}}},
    {"type": "function", "function": {
        "name": "set_value",
        "description": "Replace a field's whole contents — prefer over "
                       "select-all+type.",
        "parameters": {"type": "object", "properties": {
            "app": {"type": "string"},
            "target": {"type": "string"},
            "value": {"type": "string"}},
            "required": ["target", "value"]}}},
    {"type": "function", "function": {
        "name": "open",
        "description": "Open an app by name or a file by path",
        "parameters": {"type": "object", "properties": {
            "app": {"type": "string"},
            "path": {"type": "string"}},
            "required": []}}},
    {"type": "function", "function": {
        "name": "wait",
        "description": "Sleep for ms milliseconds",
        "parameters": {"type": "object", "properties": {
            "ms": {"type": "integer"}},
            "required": ["ms"]}}},
    {"type": "function", "function": {
        "name": "done",
        "description": "The task is fully verified complete in the observed "
                       "state. Only call after the goal state is visible.",
        "parameters": {"type": "object", "properties": {
            "reason": {"type": "string"}},
            "required": []}}},
    {"type": "function", "function": {
        "name": "stuck",
        "description": "Progress is impossible — repeated failures or missing "
                       "element. Triggers escalation.",
        "parameters": {"type": "object", "properties": {
            "reason": {"type": "string"}},
            "required": ["reason"]}}},
]

INSTRUCTIONS = """You are a GUI agent controlling macOS apps. Each turn you see
the app's accessibility elements and last action's result. Call ONE tool per
turn. Pick the action that best advances the goal; if the last action
failed, choose a different approach. Prefer elements whose names directly
match the task (digit and operator buttons for math). If a click opens an
unrelated panel, press escape or navigate back. type only works on text
fields — never on buttons. Verify the goal state is visible before calling
done."""


def post_json(url, body, timeout=900):
    req = urllib.request.Request(
        url, data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read()), time.time() - t0


class Brain:
    def __init__(self, base):
        self.url = base.rstrip("/") + "/v1/chat/completions"
        self.calls = 0
        self.tokens = 0
        self.latency = 0.0

    def act(self, messages, effort="none", max_tokens=400):
        """One agent step. Returns (assistant_message, tool_call_or_None, dt).

        The raw assistant message is returned so the caller can append it to
        the conversation (required for tool-call turns).

        effort="none" prefills <think></think> (fast, direct action);
        effort=None leaves thinking on (reasoning_content, then the call).
        LFM3-1.7B's behavior is erratic across turn position: step-1 user
        prompts act cleanly with thinking off, but tool-history turns with
        complex goals deliberate in content until length — the retry path
        in run_task escalates to thinking-on when the cheap call parse-fails.
        """
        body = {"messages": messages, "tools": TOOLS, "tool_choice": "auto",
                "temperature": 0, "max_tokens": max_tokens}
        if effort is not None:
            body["reasoning_effort"] = effort
        resp, dt = post_json(self.url, body)
        self.calls += 1
        self.latency += dt
        usage = resp.get("usage", {})
        self.tokens += usage.get("completion_tokens", 0)
        msg = resp["choices"][0]["message"]
        tcs = msg.get("tool_calls") or []
        if tcs:
            fn = tcs[0].get("function", {})
            a = fn.get("arguments")
            if isinstance(a, str):
                try:
                    args = json.loads(a)
                except json.JSONDecodeError:
                    args = {}
            else:
                args = a if isinstance(a, dict) else {}
            return msg, {"tool": fn.get("name", "PARSE_FAIL"), "args": args}, dt
        content = (msg.get("content") or "").strip()
        # No tool call: try to salvage a JSON action from content.
        m = re.search(r"\{.*\}", content, re.S)
        if m:
            try:
                obj = json.loads(m.group(0))
                if "action" in obj:
                    return msg, {"tool": obj["action"], "args": obj}, dt
            except json.JSONDecodeError:
                pass
        return msg, {"tool": "PARSE_FAIL", "args": {"raw": content[:200]}}, dt


class Driver:
    def __init__(self, transcript_path, brain_base, judge_kind, cap, bin_path=None):
        os.environ["APPLEDIVE_D1_URL"] = JUDGE_URLS[judge_kind]
        self.mcp = MCP([bin_path or DEFAULT_BIN, "mcp"])
        self.brain = Brain(brain_base)
        self.cap = cap
        self.judge_calls = 0
        self.transcript_path = transcript_path
        self._opened = set()
        os.makedirs(os.path.dirname(transcript_path) or ".", exist_ok=True)
        self.tf = open(transcript_path, "a", buffering=1)
        self._log({"kind": "session_start", "brain": brain_base,
                   "judge": judge_kind, "cap": cap})

    def _log(self, entry):
        entry["t"] = round(time.time(), 3)
        self.tf.write(json.dumps(entry, ensure_ascii=False) + "\n")

    def call(self, tool, args):
        t0 = time.time()
        res = self.mcp.call(tool, args)
        self._log({"kind": "call", "tool": tool, "args": args,
                   "ms": round((time.time() - t0) * 1000), "result": res})
        return res

    def note(self, text):
        self._log({"kind": "note", "text": text})

    @staticmethod
    def _activate(app):
        """CGEvent delivery (pixel clicks, key combos) only reaches the
        KEY window — re-assert frontmost. @ref AX actions don't need this.
        Escaped: app names are model-influenced strings."""
        if not app:
            return
        safe = app.replace("\\", "\\\\").replace('"', '\\"')
        subprocess.run([
            "osascript", "-e",
            f'tell application "System Events" to set frontmost of '
            f'(first process whose name is "{safe}") to true'],
            capture_output=True)
        time.sleep(0.3)

    def judge_ask(self, goal, observation, app, done_instructions=None):
        """d1-2B via appledive's native `judge` tool — one /v1/systemone
        pass over state text + the app's screenshot. d1-2B is a
        post-trained LFM3-VL checkpoint: it perceives pixels AND returns
        calibrated probabilities, so visual tasks are verifiable natively.
        Question phrasing is load-bearing — see the `done` question below.
        `done_instructions` optionally replaces the generic done question
        with a task-specific perceptual one (see JUDGE_QUESTIONS)."""
        state = f"Task: {goal}\n\nObserved state:\n{observation[:6000]}"
        # d1 verifies PERCEPTION, not goal-inference (ablation on identical
        # screenshots): abstract "is the goal achieved?" -> 0.06 even with
        # CORRECT on screen; bare evidential question -> 0.92. Task-specific
        # perceptual predicates are better still — they name the observable.
        questions = {
            "done": {"type": "noul",
                     "instructions": done_instructions or
                     "Does this app window show confirmation that the last "
                     "action was correct?"},
            "stuck": {"type": "noul",
                      "instructions": "Has the agent already attempted actions "
                                      "and failed repeatedly — the same action "
                                      "looping, a dead end, or an element that "
                                      "remains unreachable after tries? A fresh "
                                      "task with no actions yet is NOT stuck."},
        }
        args = {"questions": json.dumps(questions), "state": state}
        if app:
            args["app"] = app
        self.judge_calls += 1
        res = self.call("judge", args)
        text = res.get("text", "") if isinstance(res, dict) else str(res)
        payload = text.split("\n", 1)[1] if "\n" in text else text
        try:
            answers = json.loads(payload)
        except json.JSONDecodeError:
            answers = {}
        # isError covers Capture failures; a parsed {"error": ...} body
        # covers systemone HTTP 4xx/5xx (Tools.swift returns ok() on
        # non-200 — fixed there too, but stay defensive here). Either way,
        # degrade to a text-only pass rather than losing the signal.
        degraded = res.get("isError") or "error" in answers or not answers
        if degraded and args.get("app"):
            args.pop("app")
            res = self.call("judge", args)
            text = res.get("text", "") if isinstance(res, dict) else str(res)
            payload = text.split("\n", 1)[1] if "\n" in text else text
            try:
                answers = json.loads(payload)
            except json.JSONDecodeError:
                answers = {}
        return answers

    _INTERACTIVE = ("button", "link", "menuitem", "checkbox", "textfield",
                    "textarea", "searchfield", "popupbutton", "incrementor",
                    "slider", "radiobutton", "tab", "cell")

    def state_text(self, app, max_lines=12, max_elements=40):
        """Compressed observation for the brain."""
        return _compress_state(self.state_raw(app, max_lines, max_elements))

    def state_raw(self, app, max_lines=40, max_elements=40):
        """Full `state` output — for grading, where OCR text matters."""
        res = self.call("state", {"app": app, "maxLines": max_lines,
                                  "maxElements": max_elements})
        return res.get("text", "") if isinstance(res, dict) else str(res)

    def find_matches(self, app, query, role=None):
        args = {"app": app, "text": query}
        if role:
            args["role"] = role
            args.pop("text")
        res = self.call("find", args)
        text = res.get("text", "") if isinstance(res, dict) else str(res)
        try:
            data = json.loads(text)
            return data.get("matches", []) if isinstance(data, dict) else []
        except json.JSONDecodeError:
            return []

    def find_ref(self, app, query, editable_only=False, role=None):
        """Best ref for type/set_value: prefer interactive editable elements."""
        editable_roles = ("text", "field", "area", "combo", "search", "secure")
        matches = self.find_matches(app, query, role=role)
        candidates = [m for m in matches if m.get("ref_id")]
        if editable_only:
            # Hard requirement: never let `type` land on a button.
            candidates = [m for m in candidates
                          if any(r in (m.get("role") or "").lower()
                                 for r in editable_roles)]
        if not candidates:
            return None
        return candidates[0]["ref_id"]

    def execute(self, tool, args, app):
        """Map a brain tool call to appledive tool calls. Returns result dict."""
        a = args.get("app") or app
        # Small models sometimes emit numbers where the schema says string
        # ("target": 7) — coerce rather than crash the episode.
        target = str(args.get("target") or "")
        if tool == "click":
            if not target:
                return {"error": "click needs a target element name"}
            # refs look like @<window>:e<N>; bare names go through appledive's
            # AX->OCR->VLM target resolution instead. The @ is load-bearing:
            # Policy.app(forRef:) and audited() verification parse it —
            # stripping it silently disables per-app policy + pixel diff.
            if target.startswith("@") or re.fullmatch(r"[\w-]+:e\d+", target):
                ref = target if target.startswith("@") else "@" + target
                return self.call("click", {"ref": ref})
            # Pixel/target clicks are CGEventPostToPid — AppKit delivers
            # mouseDown only to the KEY window, so the target must be
            # frontmost. On a machine where the user lives in another app
            # (Rex re-fronts itself), frontmost decays between steps;
            # re-assert per click. (@ref clicks are headless AX actions
            # and need no activation.)
            self._activate(a)
            cargs = {"target": target, "model": True}
            if a:
                cargs["app"] = a
            return self.call("click", cargs)
        if tool == "type":
            # No target: grab the app's first editable element directly.
            if target:
                ref = self.find_ref(a, target, editable_only=True)
            else:
                ref = next((r for r in (
                    self.find_ref(a, "", role=role)
                    for role in ("textarea", "textfield", "text field")) if r),
                    None)
            if not ref:
                return {"error": f"type: no editable element matching "
                                 f"{target or '(any field)'!r} — "
                                 "buttons need click, not type"}
            targs = {"ref": ref, "text": args.get("text", "")}
            if a:
                targs["app"] = a
            return self.call("type", targs)
        if tool == "press":
            # Key combos are CGEvent too — same key-window requirement.
            self._activate(a)
            pargs = {"combo": args.get("combo", "return")}
            if a:
                pargs["app"] = a
            return self.call("press", pargs)
        if tool == "set_value":
            ref = self.find_ref(a, target, editable_only=True)
            if not ref:
                return {"error": f"set_value: no element matching {target!r}"}
            return self.call("set_value", {"ref": ref,
                                           "value": args.get("value", "")})
        if tool == "open":
            oargs = {k: args[k] for k in ("app", "path", "url") if args.get(k)}
            if not oargs:
                oargs = {"app": target or a}
            # `agent-desktop launch` opens a NEW window per call for
            # multi-window apps (Calculator accumulated 2 visible windows ->
            # AMBIGUOUS_TARGET on every click). Idempotent per session.
            key = json.dumps(oargs, sort_keys=True)
            if key in self._opened:
                return {"text": f"already open: {oargs}"}
            res = self.call("open", oargs)
            if not res.get("isError"):
                self._opened.add(key)
            return res
        if tool == "wait":
            return self.call("wait", {"ms": int(args.get("ms") or 1000)})
        return {"skipped": tool}

    def run_task(self, task):
        """One episode. Returns a result dict."""
        name, goal, app, setup, grade = task
        result = {"task": name, "success": False, "steps": 0,
                  "escalations": [], "end": "cap"}
        self.note(f"=== TASK {name}: {goal}")
        if setup:
            setup(self)
        # LFM3-1.7B degenerates when instructions arrive as a system-role
        # message — keep the brief inside the first user turn (verified:
        # system role -> whitespace-padded JSON and wrong action class).
        # The conversation must end on a `tool` message each step: the
        # agentic training pattern is assistant tool_call -> tool_response
        # -> assistant. Inserting a `user` state message mid-loop makes the
        # model treat it as a new turn and deliberate instead of acting
        # (verified: identical prompt emits a clean tool_call until a
        # tool-result turn exists, then 400 tokens of prose).
        obs_raw = self.state_raw(app)
        obs = _compress_state(_elements_first(obs_raw))
        messages = [
            {"role": "user", "content":
                f"{INSTRUCTIONS}\n\nTask: {goal}\nApp: {app or 'focused app'}"
                f"\n\nCurrent screen state:\n{obs[:4000]}"},
        ]
        last_sig = None
        repeat = 0
        parse_fails = 0
        for step in range(1, self.cap + 1):
            result["steps"] = step
            jt0 = time.time()
            answers = self.judge_ask(goal, obs_raw, app,
                                     JUDGE_QUESTIONS.get(name))
            jdt = time.time() - jt0
            done_p = _prob(answers, "done")
            stuck_p = _prob(answers, "stuck")
            self.note(f"step {step}: judge done={done_p:.3f} "
                      f"stuck={stuck_p:.3f} ({jdt * 1000:.0f}ms)")
            if done_p >= DONE_THRESHOLD:
                grade_ok, grade_note = grade(self, app)
                result.update(success=bool(grade_ok), end="judge_done",
                              grade=grade_note)
                break
            # `stuck` is a trajectory property — the judge can't know the
            # agent is stuck before it has acted (step-1 false positive on
            # no-AX surfaces: empty AX tree reads as "element not found").
            if step >= 3 and stuck_p >= STUCK_THRESHOLD:
                result["escalations"].append(f"step {step}: judge stuck={stuck_p:.2f}")
                result["end"] = "escalated_stuck"
                break
            msg, call, bdt = self.brain.act(messages)
            if call["tool"] == "PARSE_FAIL":
                # Cheap call deliberated instead of acting — escalate to
                # thinking-on with a real token budget, same messages.
                msg2, call2, bdt2 = self.brain.act(messages, effort=None,
                                                 max_tokens=1200)
                bdt += bdt2
                if call2["tool"] != "PARSE_FAIL":
                    msg, call = msg2, call2
                self.note(f"step {step}: brain retry "
                          f"{'recovered' if call['tool'] != 'PARSE_FAIL' else 'still parse fail'}")
            messages.append(msg)  # assistant turn (may carry tool_calls)
            tool, args = call["tool"], call["args"]
            detail = args.get("target") or args.get("combo") or \
                args.get("text") or args.get("value") or args.get("reason") or ""
            self.note(f"step {step}: brain {tool} {str(detail)[:80]} ({bdt:.1f}s)")
            sig = json.dumps({"t": tool, "a": args}, sort_keys=True)
            repeat = repeat + 1 if sig == last_sig else 0
            last_sig = sig
            rejected_done = None
            if tool == "stuck":
                result["escalations"].append(
                    f"step {step}: brain stuck: {args.get('reason','')[:80]}")
                result["end"] = "escalated_stuck"
                break
            if tool == "done":
                grade_ok, grade_note = grade(self, app)
                if grade_ok:
                    result.update(success=True, end="brain_done",
                                  grade=grade_note)
                    break
                # The brain proposes done; verification disposes. A wrong
                # claim is rejected back as a tool result and the episode
                # continues — instant-fail on a bad guess wastes the run.
                result["escalations"].append(
                    f"step {step}: brain done rejected: {grade_note}")
                rejected_done = ("done rejected — verification says the goal "
                                 f"is NOT achieved ({grade_note}). Keep working.")
            if tool == "PARSE_FAIL":
                parse_fails += 1
                result["escalations"].append(f"step {step}: brain parse fail")
                if parse_fails >= 3:
                    result["end"] = "escalated_parse"
                    break
                # Keep the tool-call pattern intact: synthesize the failed
                # call so the tool response below has a matching turn.
                msg["tool_calls"] = [{
                    "id": f"call_parse_{step}", "type": "function",
                    "function": {"name": "invalid_action",
                                 "arguments": json.dumps(
                                     {"raw": str(args.get("raw", ""))[:200]})}}]
                obs_result = {"error": "previous response was not a valid "
                                      "tool call; respond with exactly one "
                                      "tool call from the tools list"}
            else:
                parse_fails = 0
                if repeat >= REPEAT_LIMIT:
                    result["escalations"].append(
                        f"step {step}: same call x{REPEAT_LIMIT}")
                    result["end"] = "escalated_repeat"
                    break
                obs_result = ({"error": rejected_done} if rejected_done
                              else self.execute(tool, args, app))
            result_text = obs_result.get("text", "") if isinstance(obs_result, dict) \
                else str(obs_result)
            err = obs_result.get("error") if isinstance(obs_result, dict) else None
            self.note(f"step {step}: act -> {(err or result_text)[:160]}")
            # Next observation rides inside the tool response — the trained
            # agentic turn is assistant call -> tool result -> assistant.
            obs_raw = self.state_raw(app)
            obs = _compress_state(_elements_first(obs_raw))
            tool_msg = {"role": "tool",
                        "tool_call_id": (msg.get("tool_calls") or [{}])[0]
                        .get("id", f"call_{step}"),
                        "content": ((err or result_text or "ok")[:600]
                                    + f"\n\nCurrent screen state:\n{obs[:1500]}")}
            messages.append(tool_msg)
        else:
            result["end"] = "cap"
        grade_ok, grade_note = grade(self, app)
        result["final_grade"] = grade_note
        if result["end"] == "cap":
            result["success"] = bool(grade_ok)
        self.note(f"=== TASK {name} END success={result['success']} "
                  f"end={result['end']} steps={result['steps']}")
        return result

    def close(self):
        self._log({"kind": "session_end"})
        self.tf.close()
        self.mcp.close()


_COMPRESS_ROLES = re.compile(
    r'^- (button|link|menuitem|checkbox|textfield|textarea|searchfield|'
    r'popupbutton|incrementor|slider|radiobutton|tab|cell|statictext) '
    r'"([^"]+)"')


def _compress_state(text, cap=30):
    """Distill `state` output for a small brain: header + quoted interactive
    elements only, refs/state-flags/value-annotations stripped, capped.
    Whitelist, not blacklist — unquoted lines (scrollareas, groups, OCR
    failures, value echoes) are exactly what sends LFM3-1.7B into unbounded
    deliberation; verified: the same task emits a clean tool_call once the
    observation is this compact."""
    out, kept = [], 0
    for line in text.split("\n"):
        if line.startswith(("app:", "screen:")):
            out.append(line)
            continue
        m = _COMPRESS_ROLES.match(line)
        if m and kept < cap:
            kept += 1
            line = re.sub(r' ="[^"]*"', "", line)   # drop ="value" echoes
            line = re.sub(r" @\S+$", "", line)        # strip ref
            line = re.sub(r" \[[^\]]*\]", "", line)   # strip [states]
            out.append(line)
    return "\n".join(out)


def _elements_first(text):
    """Reorder `state` output: header, then AX elements, then OCR lines.
    Small brains anchor on the first list they see, and elements are what
    actions target; OCR noise goes last."""
    m = re.search(r"^elements \(AX", text, re.M)
    t = re.search(r"^text \(", text, re.M)
    if not m or not t or t.start() > m.start():
        return text
    header = text[: t.start()].rstrip()
    ocr = text[t.start(): m.start()].rstrip()
    elements = text[m.start():].rstrip()
    return f"{header}\n{elements}\n\n{ocr}"


def _prob(answers, name):
    a = answers.get(name) or {}
    # systemone answer shapes: noul -> {"noul": P}; choice/score ->
    # {"confidence": P, "probabilities": {...}}.
    for key in ("noul", "probability", "p_yes", "confidence", "score",
                "value"):
        if isinstance(a.get(key), (int, float)):
            return float(a[key])
    # choice-style answers: {"answer": ..., "probabilities": {...}}
    probs = a.get("probabilities") or {}
    if probs:
        return float(max(probs.values()))
    return 0.0


# ---------------- tasks (same four as tasks_loop.md) ----------------

def setup_calc(d):
    d.call("open", {"app": "Calculator"})
    time.sleep(1.5)
    # Calculator persists its mode across launches — units-conversion mode
    # ("Input Unit"/"Swap Units" AX buttons) has no normal display/keypad and
    # makes every task impossible. Detect and reset to basic mode.
    if "Input Unit" in d.state_raw("Calculator") or "Swap Units" in d.state_raw("Calculator"):
        d.call("quit", {"app": "Calculator"})
        time.sleep(1.0)
        subprocess.run(["defaults", "delete", "com.apple.calculator"], capture_output=True)
        time.sleep(0.5)
        d.call("open", {"app": "Calculator"})
        time.sleep(1.5)


def setup_textedit(d):
    path = "/tmp/bench_t2_local.txt"
    with open(path, "w") as f:
        f.write("")
    d.call("open", {"path": path})
    time.sleep(1.5)


def grade_calc_408(d, app):
    txt = d.state_raw("Calculator")
    ok = "408" in txt
    return ok, f"state contains 408: {ok}"


def grade_textedit_contains(needle, forbid=()):
    def g(d, app):
        txt = d.state_raw("TextEdit", max_lines=60, max_elements=40)
        ok = needle in txt and not any(b in txt for b in forbid)
        return ok, f"contains {needle!r}: {needle in txt}; forbidden absent: {not any(b in txt for b in forbid)}"
    return g


def _grade_calc_1000(d, app):
    txt = d.state_raw("Calculator")
    ok = ("1,000" in txt) or ("1000" in txt)
    return ok, f"display shows 1000: {ok}"


def setup_finder(d):
    """Finder at Home — task is to reach Downloads via the sidebar."""
    subprocess.run(["open", os.path.expanduser("~")], capture_output=True)
    time.sleep(1.5)


def grade_finder_downloads(d, app):
    out = subprocess.run(
        ["osascript", "-e",
         'tell application "Finder" to get name of front window'],
        capture_output=True, text=True, timeout=10)
    title = out.stdout.strip()
    ok = "downloads" in title.lower()
    return ok, f"Finder front window: {title!r}"


def setup_safari(d):
    """Safari open; baseline tab count recorded for the grade delta."""
    subprocess.run(["open", "-a", "Safari"], capture_output=True)
    time.sleep(2.0)
    out = subprocess.run(
        ["osascript", "-e",
         'tell application "Safari" to count tabs of front window'],
        capture_output=True, text=True, timeout=10)
    try:
        n = int(out.stdout.strip())
    except ValueError:
        n = 0
    with open("/tmp/bench_w3_baseline.txt", "w") as f:
        f.write(str(n))


def grade_safari_newtab(d, app):
    out = subprocess.run(
        ["osascript", "-e",
         'tell application "Safari" to count tabs of front window'],
        capture_output=True, text=True, timeout=10)
    try:
        n = int(out.stdout.strip())
    except ValueError:
        n = 0
    try:
        base = int(open("/tmp/bench_w3_baseline.txt").read().strip())
    except OSError:
        base = 0
    ok = n > base
    return ok, f"tabs {base} -> {n}"


def setup_noax(d):
    """Native no-AX app: one NSWindow + custom NSView drawing four colored
    shapes as raw pixels — AX exposes only the window, OCR sees no text.
    Only the VLM path can ground. Correct click sets title NOAX:CORRECT."""
    subprocess.run(["pkill", "-f", "NoAXApp"], capture_output=True)
    time.sleep(0.5)
    subprocess.Popen([os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                   "noax", "NoAXApp"), "green_square"],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1.5)
    # Pixel clicks are CGEventPostToPid — AppKit only delivers mouseDown to
    # the KEY window, so the app must be frontmost. `app.activate()` inside
    # the binary is ignored for non-LaunchServices launches; AppleScript
    # frontmost is the reliable path (verified: click no-ops until set).
    subprocess.run([
        "osascript", "-e",
        'tell application "System Events" to set frontmost of '
        '(first process whose name is "NoAXApp") to true'],
        capture_output=True)
    time.sleep(0.5)


# Task-specific perceptual done-questions for the d1 judge. d1-2B verifies
# what it can SEE, not abstract goal completion — each question names the
# concrete observable (display value, document text, on-screen confirmation).
# These mirror what grade() checks, phrased as perception.
JUDGE_QUESTIONS = {
    "T1": "Does the Calculator window show the number 408 on its display?",
    "T2": "Does the TextEdit document contain the sentence 'the quick "
          "brown fox jumps over the lazy dog'?",
    "T3": "Does the TextEdit document show 'final version' and no longer "
          "show 'the quick brown fox'?",
    "T4": "Does the Calculator window show the number 1000 on its display?",
    "T5": "Does the NoAX app window show the word CORRECT?",
    "W1": "Does the Calculator window show the number 42 on its display?",
    "W2": "Does the frontmost Finder window show the Downloads folder?",
    "W3": "Does the Safari window show more than one tab?",
}


def grade_noax(d, app):
    txt = d.state_raw("NoAXApp", max_lines=10, max_elements=5)
    ok = "NOAX:CORRECT" in txt
    return ok, f"window title NOAX:CORRECT: {ok}"


TASKS = {
    "T1": ("T1", "In Calculator, compute 17 × 24 and leave the result displayed.",
           "Calculator", setup_calc, grade_calc_408),
    "T2": ("T2", "In the TextEdit document, type the sentence "
           "'the quick brown fox jumps over the lazy dog' and press Return.",
           "TextEdit", setup_textedit,
           grade_textedit_contains("the quick brown fox jumps over the lazy dog")),
    "T3": ("T3", "In the same TextEdit document, replace the entire contents with "
           "'final version' (no other text should remain).",
           "TextEdit", None,
           grade_textedit_contains("final version", forbid=("quick brown fox",))),
    "T4": ("T4", "In Calculator, compute 999 + 1 and confirm the display reads 1000 "
           "before finishing.", "Calculator", setup_calc, _grade_calc_1000),
    "T5": ("T5", "In the NoAX app window, click the green square.",
           "NoAXApp", setup_noax, grade_noax),
    # Real-app workflows: dense macOS chrome, no synthetic fixtures.
    "W1": ("W1", "In Calculator, compute 15 + 27 and leave the result "
           "displayed.", "Calculator", setup_calc,
           lambda d, a: ("42" in d.state_raw("Calculator"),
                         "display shows 42")),
    "W2": ("W2", "In Finder, open your Downloads folder.",
           "Finder", setup_finder, grade_finder_downloads),
    "W3": ("W3", "In Safari, open a new tab.",
           "Safari", setup_safari, grade_safari_newtab),
}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--task", action="append", choices=sorted(TASKS),
                    help="task id; repeatable (default: all)")
    ap.add_argument("--transcript", default="benchmarks/transcripts/local_brain.jsonl")
    ap.add_argument("--brain", default=BRAIN_DEFAULT)
    ap.add_argument("--judge", choices=sorted(JUDGE_URLS), default="native")
    ap.add_argument("--cap", type=int, default=15)
    ap.add_argument("--bin", default=DEFAULT_BIN)
    args = ap.parse_args()

    ids = args.task or sorted(TASKS)
    d = Driver(args.transcript, args.brain, args.judge, args.cap, args.bin)
    results = []
    try:
        for tid in ids:
            bt0, jc0 = d.brain.tokens, d.judge_calls
            r = d.run_task(TASKS[tid])
            r["brain_tokens"] = d.brain.tokens - bt0
            r["judge_calls_t"] = d.judge_calls - jc0
            results.append(r)
    finally:
        d.close()

    print("\n===== RESULTS =====")
    for r in results:
        print(f"{r['task']}: {'PASS' if r['success'] else 'FAIL'} "
              f"end={r['end']} steps={r['steps']} "
              f"brain_tok={r.get('brain_tokens', d.brain.tokens)} "
              f"judge_calls={r.get('judge_calls_t', d.judge_calls)} "
              f"escalations={r['escalations']}")
    npass = sum(1 for r in results if r["success"])
    print(f"score: {npass}/{len(results)}")
    sys.exit(0 if npass == len(results) else 1)


if __name__ == "__main__":
    main()
