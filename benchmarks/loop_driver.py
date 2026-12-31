#!/usr/bin/env python3
"""Persistent appledive MCP bridge for agent-driven loop benchmarks.

Holds one `appledive mcp` subprocess open so per-process state (verify
diffs, grounder) stays warm. Protocol on stdin, one JSON result per line:

  call <tool> <json-args>   -> prints the tool's text result
  note <text>               -> appends a marker to the transcript
  quit                      -> exits

Every exchange is appended to the transcript JSONL (--transcript).
Stdlib only; Python 3.9+.
"""
import json
import os
import subprocess
import sys
import time

DEFAULT_BIN = os.path.expanduser(
    "~/Projects/appledive/.build/out/Products/Debug/appledive")


class MCP:
    def __init__(self, argv):
        self.proc = subprocess.Popen(
            argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, bufsize=1)
        self.next_id = 0
        self._request("initialize", {
            "protocolVersion": "2024-11-05",
            "capabilities": {},
            "clientInfo": {"name": "loop-driver", "version": "0"}})
        self._notify("notifications/initialized")

    def _send(self, obj):
        self.proc.stdin.write(json.dumps(obj) + "\n")
        self.proc.stdin.flush()

    def _notify(self, method, params=None):
        msg = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            msg["params"] = params
        self._send(msg)

    def _read_response(self, want_id):
        while True:
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError("appledive mcp closed stdout")
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            if msg.get("id") == want_id:
                return msg

    def _request(self, method, params=None):
        self.next_id += 1
        rid = self.next_id
        msg = {"jsonrpc": "2.0", "id": rid, "method": method}
        if params is not None:
            msg["params"] = params
        self._send(msg)
        return self._read_response(rid)

    def call(self, tool, args):
        resp = self._request("tools/call", {
            "name": tool, "arguments": args or {}})
        if "error" in resp:
            return {"error": resp["error"]}
        result = resp.get("result", {})
        texts = [c.get("text", "") for c in result.get("content", [])
                 if c.get("type") == "text"]
        return {"text": "\n".join(texts),
                "isError": bool(result.get("isError"))}

    def close(self):
        try:
            self.proc.kill()
        except Exception:
            pass


def main():
    argv = sys.argv[1:]
    bin_path = DEFAULT_BIN
    transcript = None
    i = 0
    while i < len(argv):
        if argv[i] == "--bin" and i + 1 < len(argv):
            bin_path = argv[i + 1]
            i += 2
        elif argv[i] == "--transcript" and i + 1 < len(argv):
            transcript = argv[i + 1]
            i += 2
        else:
            i += 1
    if transcript:
        os.makedirs(os.path.dirname(transcript) or ".", exist_ok=True)
        tf = open(transcript, "a", buffering=1)
    else:
        tf = None

    mcp = MCP([bin_path, "mcp"])

    def log(entry):
        entry["t"] = round(time.time(), 3)
        if tf:
            tf.write(json.dumps(entry) + "\n")

    log({"kind": "session_start", "bin": bin_path})
    print(json.dumps({"ready": True}), flush=True)

    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        try:
            parts = raw.split(None, 1)
            cmd = parts[0]
            rest = parts[1] if len(parts) > 1 else ""
            if cmd == "quit":
                break
            if cmd == "note":
                log({"kind": "note", "text": rest})
                print(json.dumps({"ok": True}), flush=True)
                continue
            if cmd == "call":
                # split tool name from json args on first space after tool
                tool, _, argstr = rest.partition(" ")
                args = json.loads(argstr) if argstr.strip() else {}
                t0 = time.time()
                res = mcp.call(tool, args)
                dt = round((time.time() - t0) * 1000)
                log({"kind": "call", "tool": tool, "args": args,
                     "ms": dt, "result": res})
                print(json.dumps({"ms": dt, "result": res},
                                 ensure_ascii=False), flush=True)
                continue
            print(json.dumps({"error": f"unknown cmd {cmd}"}), flush=True)
        except Exception as e:
            print(json.dumps({"error": str(e)}), flush=True)
    mcp.close()
    log({"kind": "session_end"})
    if tf:
        tf.close()


if __name__ == "__main__":
    main()
