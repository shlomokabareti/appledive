#!/usr/bin/env python3
"""Grounding benchmark: score locate strategies against AX-tree ground truth.

Engines:
  ocr — Vision OCR text boxes + fuzzy text match (the deterministic path)
  fm  — fm/AFM VLM grounding, normalized 0-1 coords (the learned path)

For each named interactive element in the AX snapshot we attempt to locate it
in the window screenshot, then check whether the predicted point lands inside
the element's real frame (screen points, mapped into window-relative space).

Usage:
    python3 benchmarks/ground.py --app Safari [--app TextEdit] \
        [--targets 20] [--scales 1600,0] [--engine ocr,fm] [--out r.json]
"""
import argparse
import difflib
import json
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

AD = "agent-desktop"
FM = "/usr/bin/fm"
OCR_SWIFT = Path(__file__).parent / "ocr.swift"
SCHEMA_NORM = {
    "type": "object", "title": "G", "additionalProperties": False,
    "properties": {
        "found": {"type": "boolean"},
        "x": {"type": "number"}, "y": {"type": "number"},
        "confidence": {"type": "number"}, "label": {"type": "string"},
    },
    "required": ["found", "x", "y", "confidence", "label"],
}
FMPROMPT = (
    'Locate the UI element described as: "{target}" in this screenshot. '
    "x,y are coordinates from 0 to 1 (fraction of image width/height, "
    "top-left origin) at the element's center. "
    "Set found=false with x=0,y=0,confidence=0 when the element is not visible."
)
INTERACTIVE_ROLES = {
    "button", "checkbox", "radio", "radiobutton", "textfield", "popupbutton",
    "menubutton", "link", "tab", "cell", "menuitem", "slider", "stepper",
    "segmented", "searchfield", "combobox", "list", "row", "textfield",
}


def run(cmd, timeout=120):
    p = subprocess.run(cmd, capture_output=True, timeout=timeout)
    return p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def ad_json(args, timeout=60):
    out, err = run([AD, *args, "--session", "appledive-bench"], timeout)
    start = out.find("{")
    if start < 0:
        raise RuntimeError(f"agent-desktop {args}: {err[:300]}")
    return json.loads(out[start:])


def pick_window(app):
    d = ad_json(["list-windows", "--app", app])
    ws = None
    def find(o):
        nonlocal ws
        if isinstance(o, list) and o and isinstance(o[0], dict) and "app_name" in o[0]:
            ws = o
        elif isinstance(o, dict):
            for v in o.values():
                if ws is None:
                    find(v)
    find(d)
    pool = [w for w in (ws or []) if not w.get("minimized")]
    if not pool:
        raise RuntimeError(f"no windows for {app}")
    return (next((w for w in pool if w.get("visible") and w.get("is_focused")), None)
            or next((w for w in pool if w.get("visible")), None)
            or pool[0])


def collect_targets(tree, max_targets):
    out, seen = [], set()
    def walk(n):
        role = (n.get("role") or "").lower()
        name = (n.get("name") or "").strip()
        b = n.get("bounds") or {}
        w, h = b.get("width", 0), b.get("height", 0)
        states = n.get("states") or []
        if (name and role in INTERACTIVE_ROLES and w >= 12 and h >= 12
                and "hidden" not in states and "disabled" not in states
                and name not in seen):
            seen.add(name)
            out.append({"name": name, "role": role,
                        "x": b["x"], "y": b["y"], "w": w, "h": h})
        for c in n.get("children", []):
            walk(c)
    walk(tree)
    return out


def in_window(t, wb):
    """Element frame must intersect the window rect to be scorable.

    Safari/web AX bounds can be negative or content-space — only trust
    geometry that lands inside the captured window."""
    x0, y0 = t["x"], t["y"]
    x1, y1 = x0 + t["w"], y0 + t["h"]
    wx1, wy1 = wb["x"] + wb["width"], wb["y"] + wb["height"]
    return x1 > wb["x"] and y1 > wb["y"] and x0 < wx1 and y0 < wy1


def png_size(path):
    out, _ = run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(path)])
    w = h = None
    for line in out.splitlines():
        if "pixelWidth" in line: w = int(line.split()[-1])
        if "pixelHeight" in line: h = int(line.split()[-1])
    return w, h


def norm(s):
    return re.sub(r"[^a-z0-9]+", " ", s.lower()).strip()


def ocr_boxes(image):
    out, err = run(["swift", str(OCR_SWIFT), image], timeout=180)
    try:
        return json.loads(out)
    except json.JSONDecodeError:
        print(f"  ocr failed: {err[:200]} {out[:200]}", file=sys.stderr)
        return []


def locate_ocr(target, boxes, iw, ih, sx, sy):
    """Fuzzy-match target text against OCR boxes. Returns (pt_x, pt_y, score, matched_text)."""
    t = norm(target)
    if not t:
        return None
    t_tok = set(t.split())
    best = (0.0, None)
    for b in boxes:
        o = norm(b["text"])
        if len(o) < 3:
            continue
        o_tok = set(o.split())
        coverage = len(t_tok & o_tok) / max(len(t_tok), 1)
        seq = difflib.SequenceMatcher(None, t, o).ratio() if len(o) >= 4 else 0.0
        score = max(coverage, seq)
        if score > best[0]:
            best = (score, b)
    if best[1] is None or best[0] < 0.6:
        return None
    b = best[1]
    cx = (b["x"] + b["w"] / 2) * sx
    cy = (b["y"] + b["h"] / 2) * sy
    return cx, cy, best[0], b["text"]


MLXPROMPT = (
    'Locate the "{target}" in this screenshot. '
    'Reply with ONLY a JSON object {{"x": <0-1 fraction of image width>, '
    '"y": <0-1 fraction of image height>}} for the element center.'
)
UITARSPROMPT = (
    'You are a GUI agent. You are given a task and a screenshot of a Mac '
    'application.\nTask: click the {target}.\n'
    "Output only the action, e.g. click(start_box='(x1,y1)')"
)
BOX_RE = re.compile(r"\(?\s*(\d{1,4})\s*,\s*(\d{1,4})\s*\)?")


def mlx_post(messages, base_url, max_tokens=60, model=None):
    import urllib.request
    body = json.dumps({
        "model": model or "mlx-community/UI-TARS-7B-DPO-4bit",
        "messages": messages,
        "max_tokens": max_tokens, "temperature": 0,
    }).encode()
    t0 = time.time()
    req = urllib.request.Request(
        base_url + "/v1/chat/completions", data=body,
        headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=300) as r:
            obj = json.loads(r.read())
    except Exception as e:
        return None, time.time() - t0, f"req: {e}"
    return obj["choices"][0]["message"]["content"], time.time() - t0, None


def mlx_ground(target, image, base_url):
    """Qwen3-VL JSON grounding via mlx_vlm.server."""
    import base64
    b64 = base64.b64encode(open(image, "rb").read()).decode()
    messages = [{"role": "user", "content": [
        {"type": "text", "text": MLXPROMPT.format(target=target)},
        {"type": "image_url",
         "image_url": {"url": "data:image/png;base64," + b64}},
    ]}]
    content, dt, err = mlx_post(
        messages, base_url, model="mlx-community/Qwen3-VL-2B-Instruct-4bit")
    if err:
        return None, dt, err
    s, e = content.find("{"), content.rfind("}")
    if s < 0 or e <= s:
        return None, dt, f"unparseable: {content[:100]}"
    try:
        return json.loads(content[s:e + 1]), dt, None
    except json.JSONDecodeError as ex:
        return None, dt, f"bad json: {ex}"


SHOWUIPROMPT = (
    'In this screenshot of a Mac app, locate the "{target}". '
    'Output the center coordinates of the element.'
)
SHOWUI_POS_RE = re.compile(r"position'?\s*:\s*'?([0-9.]+)\s+([0-9.]+)")


def showui_ground(target, image, base_url):
    """ShowUI-2B grounding; emits {'position': 'x y'} in 0-1 image space."""
    import base64
    import urllib.request
    b64 = base64.b64encode(open(image, "rb").read()).decode()
    body = json.dumps({
        "model": "mlx-community/ShowUI-2B-bf16-4bit",
        "messages": [{"role": "user", "content": [
            {"type": "text", "text": SHOWUIPROMPT.format(target=target)},
            {"type": "image_url",
             "image_url": {"url": "data:image/png;base64," + b64}},
        ]}],
        "max_tokens": 80, "temperature": 0,
    }).encode()
    t0 = time.time()
    req = urllib.request.Request(
        base_url + "/v1/chat/completions", data=body,
        headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=300) as r:
            obj = json.loads(r.read())
    except Exception as e:
        return None, time.time() - t0, f"req: {e}"
    dt = time.time() - t0
    content = obj["choices"][0]["message"]["content"]
    m = SHOWUI_POS_RE.search(content)
    if not m:
        return {"found": False}, dt, None
    x, y = float(m.group(1)), float(m.group(2))
    if not (0 <= x <= 1 and 0 <= y <= 1):
        return {"found": False}, dt, None
    return {"found": True, "x": x, "y": y}, dt, None


LFMC_PROMPT = 'Click the {target}.'
LFMC_POINT_RE = re.compile(r'"point"\s*:\s*\[\s*(\d+)\s*,\s*(\d+)\s*\]')
LFMC_TAG_RE = re.compile(r'<points?[^>]*\bx="(\d+)"[^>]*\by="(\d+)"')
LFMC_XY_RE = re.compile(r"x\s*=\s*(\d{1,4})\s*,?\s*y\s*=\s*(\d{1,4})")
LFMC_ARR_RE = re.compile(r"\[\s*(\d{1,4})\s*,\s*(\d{1,4})"
                         r"(?:\s*,\s*(\d{1,4})\s*,\s*(\d{1,4}))?\s*\]")


def _image_size(path):
    import subprocess
    out = subprocess.run(
        ["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(path)],
        capture_output=True, text=True, check=True).stdout
    w = int([l for l in out.splitlines() if "pixelWidth" in l][0].split()[-1])
    h = int([l for l in out.splitlines() if "pixelHeight" in l][0].split()[-1])
    return w, h


def _edge_pad_square(image, size=1024):
    """Aspect-fit + edge-replicate pad to a square PNG.

    Returns (path, (ox, oy, nw, nh)) — content rect within the `size` canvas,
    needed to map model coords (canvas space) back to image space."""
    import hashlib
    import subprocess
    src = Path(image)
    out = Path(tempfile.gettempdir()) / (
        "edgepad_" + hashlib.md5(f"{src}:{src.stat().st_mtime}".encode()).hexdigest()[:12]
        + f"_{size}.png")
    if not out.exists():
        subprocess.run(
            ["uv", "run", "--with", "pillow", "python",
             str(Path(__file__).parent / "edgepad.py"), str(src), str(out), str(size)],
            check=True, capture_output=True)
    w, h = _image_size(src)
    scale = min(size / w, size / h)
    nw, nh = max(1, round(w * scale)), max(1, round(h * scale))
    return str(out), ((size - nw) // 2, (size - nh) // 2, nw, nh)


def _lfmc_parse(content, reasoning, iw=None, ih=None, geom=None):
    """First coord pair found in content-then-reasoning text, image-normalized."""
    def norm_pair(a, b):
        x, y = int(a), int(b)
        if x > 1000 and iw and x <= iw:
            x = x * 1000 / iw
        if y > 1000 and ih and y <= ih:
            y = y * 1000 / ih
        if x > 1000 or y > 1000:
            return None
        return x / 1000.0, y / 1000.0

    def to_image_space(pair):
        if pair is None:
            return None
        x, y = pair
        if geom is None:
            return x, y
        ox, oy, nw, nh = geom
        cx = (x * 1024 - ox) / nw
        cy = (y * 1024 - oy) / nh
        return min(max(cx, 0.0), 1.0), min(max(cy, 0.0), 1.0)

    for text in (content, reasoning):
        m = LFMC_POINT_RE.search(text) or LFMC_TAG_RE.search(text)
        if m:
            pair = norm_pair(m.group(1), m.group(2))
            if pair:
                x, y = to_image_space(pair)
                return {"found": True, "x": x, "y": y}
        m = LFMC_ARR_RE.search(text)
        if m:
            if m.group(3) is not None:
                cx = (int(m.group(1)) + int(m.group(3))) / 2
                cy = (int(m.group(2)) + int(m.group(4))) / 2
                pair = norm_pair(cx, cy)
            else:
                pair = norm_pair(m.group(1), m.group(2))
            if pair:
                x, y = to_image_space(pair)
                return {"found": True, "x": x, "y": y}
    m = LFMC_XY_RE.search(reasoning) or LFMC_XY_RE.search(content)
    if m:
        pair = norm_pair(m.group(1), m.group(2))
        if pair:
            x, y = to_image_space(pair)
            return {"found": True, "x": x, "y": y}
    return {"found": False}


def lfmc_ground(target, image, base_url, iw=None, ih=None, model="lfm3cu",
                edge_pad=False, stream_early=False):
    """LFM3-VL-2B-ComputerUse via llama-server (or CoreAI llm-server).

    Emits coords normalized 0-1000 (ScreenSpot convention) in whichever of
    several formats the model picks: {"point":[x,y]}, <points x= y=>,
    bare [x,y] or bbox [x1,y1,x2,y2], or free-text x=N,y=N in reasoning.
    stream_early aborts the SSE stream at the first coord match — for models
    that deliberate at length in reasoning_content before answering.
    Returns (resp_dict_with_x_y_0to1, dt, err)."""
    import base64
    import urllib.request
    geom = None
    if edge_pad:
        image, geom = _edge_pad_square(image)
    b64 = base64.b64encode(open(image, "rb").read()).decode()
    body = {
        "model": model,
        "messages": [{"role": "user", "content": [
            {"type": "text", "text": LFMC_PROMPT.format(target=target)},
            {"type": "image_url",
             "image_url": {"url": "data:image/png;base64," + b64}},
        ]}],
        "max_tokens": 1200, "temperature": 0,
    }
    if stream_early:
        body["stream"] = True
    t0 = time.time()
    req = urllib.request.Request(
        base_url + "/v1/chat/completions", data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json"})
    try:
        resp = urllib.request.urlopen(req, timeout=300)
    except Exception as e:
        return None, time.time() - t0, f"req: {e}"

    if not stream_early:
        try:
            obj = json.loads(resp.read())
        except Exception as e:
            return None, time.time() - t0, f"req: {e}"
        dt = time.time() - t0
        msg = obj["choices"][0]["message"]
        result = _lfmc_parse(msg.get("content") or "",
                              msg.get("reasoning_content") or "", iw, ih, geom)
        return result, dt, None

    # Streamed: accumulate deltas, return at the first coord match.
    content_parts, reasoning_parts = [], []
    try:
        for raw in resp:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            payload = line[5:].strip()
            if payload == "[DONE]":
                break
            try:
                chunk = json.loads(payload)
            except json.JSONDecodeError:
                continue
            for choice in chunk.get("choices") or []:
                delta = choice.get("delta") or {}
                if delta.get("content"):
                    content_parts.append(delta["content"])
                if delta.get("reasoning_content"):
                    reasoning_parts.append(delta["reasoning_content"])
            hit = _lfmc_parse("".join(content_parts), "".join(reasoning_parts),
                              iw, ih, geom)
            if hit.get("found"):
                resp.close()
                return hit, time.time() - t0, None
    except Exception as e:
        return None, time.time() - t0, f"stream: {e}"
    dt = time.time() - t0
    result = _lfmc_parse("".join(content_parts), "".join(reasoning_parts),
                         iw, ih, geom)
    return result, dt, None


def coreai_ground(target, image, base_url, model=None):
    """Qwen3-VL via Apple's llm-server (CoreAI .aimodel bundle).

    Same OpenAI chat-completions shape as mlx_post; returns parsed JSON
    with 0-1 coords like mlx_ground."""
    import base64
    import urllib.request
    b64 = base64.b64encode(open(image, "rb").read()).decode()
    messages = [{"role": "user", "content": [
        {"type": "text", "text": MLXPROMPT.format(target=target)},
        {"type": "image_url",
         "image_url": {"url": "data:image/png;base64," + b64}},
    ]}]
    body = json.dumps({
        "model": model or "qwen3_vl_2b",
        "messages": messages,
        "max_tokens": 60, "temperature": 0,
    }).encode()
    t0 = time.time()
    req = urllib.request.Request(
        base_url + "/v1/chat/completions", data=body,
        headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=300) as r:
            obj = json.loads(r.read())
    except Exception as e:
        return None, time.time() - t0, f"req: {e}"
    dt = time.time() - t0
    content = obj["choices"][0]["message"]["content"]
    s, e = content.find("{"), content.rfind("}")
    if s < 0 or e <= s:
        return None, dt, f"unparseable: {content[:100]}"
    try:
        return json.loads(content[s:e + 1]), dt, None
    except json.JSONDecodeError as ex:
        return None, dt, f"bad json: {ex}"


def uitars_ground(target, image, base_url):
    """UI-TARS-7B-DPO native action grounding; coords are 0-1000 image space.

    Returns (resp_dict_with_x_y_0to1, dt, err) matching fm_ground's shape."""
    import base64
    b64 = base64.b64encode(open(image, "rb").read()).decode()
    messages = [{"role": "user", "content": [
        {"type": "text", "text": UITARSPROMPT.format(target=target)},
        {"type": "image_url",
         "image_url": {"url": "data:image/png;base64," + b64}},
    ]}]
    content, dt, err = mlx_post(messages, base_url, max_tokens=80)
    if err:
        return None, dt, err
    m = BOX_RE.search(content)
    if not m:
        return {"found": False}, dt, None
    x, y = int(m.group(1)), int(m.group(2))
    if x > 1000 or y > 1000:
        return {"found": False}, dt, None
    return {"found": True, "x": x / 1000.0, "y": y / 1000.0}, dt, None


def fm_ground(target, image, schema_path):
    t0 = time.time()
    out, err = run([FM, "respond", FMPROMPT.format(target=target),
                    "--image", image, "--schema", schema_path,
                    "--no-stream", "--greedy"], timeout=180)
    dt = time.time() - t0
    raw = out.strip()
    s, e = raw.find("{"), raw.rfind("}")
    if s < 0 or e <= s:
        return None, dt, f"unparseable: {raw[:100]}"
    try:
        return json.loads(raw[s:e + 1]), dt, None
    except json.JSONDecodeError as ex:
        return None, dt, f"bad json: {ex}"


def score_point(pt_x, pt_y, t, wb, tol):
    ex0, ey0 = t["x"] - wb["x"], t["y"] - wb["y"]
    ex1, ey1 = ex0 + t["w"], ey0 + t["h"]
    inside = (ex0 - tol <= pt_x <= ex1 + tol and ey0 - tol <= pt_y <= ey1 + tol)
    dist = (((pt_x - (ex0 + t["w"] / 2)) ** 2 +
             (pt_y - (ey0 + t["h"] / 2)) ** 2) ** 0.5)
    return inside, round(dist, 1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", action="append", required=True)
    ap.add_argument("--targets", type=int, default=20)
    ap.add_argument("--scales", default="1600,0")
    ap.add_argument("--engine", default="ocr,fm")
    ap.add_argument("--mlx-url", default="http://127.0.0.1:8765")
    ap.add_argument("--lfmc-url", default="http://127.0.0.1:8766")
    ap.add_argument("--coreai-url", default="http://127.0.0.1:8080")
    ap.add_argument("--coreai-model", default="qwen3_vl_2b")
    ap.add_argument("--tol", type=float, default=8.0)
    ap.add_argument("--out", default=None)
    args = ap.parse_args()
    engines = [e.strip() for e in args.engine.split(",")]
    scales = [int(s) for s in args.scales.split(",")]

    schema_path = Path(tempfile.mkstemp(suffix=".json")[1])
    schema_path.write_text(json.dumps(SCHEMA_NORM))
    results = []

    for app in args.app:
        win = pick_window(app)
        wid, wb = win["id"], win["bounds"]
        print(f"\n=== {app} {wid} '{win.get('title')}' "
              f"{wb['width']:.0f}x{wb['height']:.0f}pt ===")
        snap = ad_json(["snapshot", "--app", app, "--window-id", wid,
                        "--include-bounds", "-i"])
        all_targets = collect_targets(snap["data"]["tree"], args.targets * 4)
        targets = [t for t in all_targets if in_window(t, wb)]
        if len(targets) > args.targets:
            step = len(targets) / args.targets
            targets = [targets[int(i * step)] for i in range(args.targets)]
        skipped = len(all_targets) - len(targets)
        print(f"{len(targets)} targets ({skipped} off-window/unscorable)")

        full = Path(tempfile.mkstemp(suffix=".png")[1])
        ad_json(["screenshot", "--app", app, "--window-id", wid, str(full)])
        fw, fh = png_size(full)
        print(f"screenshot {fw}x{fh}px")

        scale_imgs = []
        for s in scales:
            img = Path(tempfile.mkstemp(suffix=".png")[1])
            if s > 0:
                run(["sips", "-Z", str(s), "--out", str(img), str(full)])
            else:
                img.write_bytes(full.read_bytes())
            iw, ih = png_size(img)
            sx, sy = wb["width"] / iw, wb["height"] / ih
            scale_imgs.append((s, str(img), iw, ih, sx, sy))

        # OCR once per scale image (cached)
        ocr_cache = {}
        if "ocr" in engines:
            for s, img, iw, ih, sx, sy in scale_imgs:
                t0 = time.time()
                boxes = ocr_boxes(img)
                ocr_cache[s] = (boxes, time.time() - t0)
                print(f"  scale {s}: {iw}x{ih}px, {len(boxes)} ocr boxes "
                      f"({ocr_cache[s][1]:.1f}s)")

        for t in targets:
            row = {"app": app, "target": t["name"], "role": t["role"],
                   "bounds": t, "engines": {}}
            for s, img, iw, ih, sx, sy in scale_imgs:
                if "ocr" in engines:
                    boxes, _ = ocr_cache[s]
                    hit = locate_ocr(t["name"], boxes, iw, ih, sx, sy)
                    cell = {"engine": "ocr"}
                    if hit is None:
                        cell["found"] = False
                    else:
                        px, py, score, mtext = hit
                        inside, dist = score_point(px, py, t, wb, args.tol)
                        cell.update(found=True, hit=inside, dist_pt=dist,
                                    match_score=round(score, 2),
                                    matched=mtext)
                    row["engines"].setdefault("ocr", {})[str(s)] = cell
                if "mlx" in engines:
                    resp, dt, err = mlx_ground(t["name"], img, args.mlx_url)
                    cell = {"engine": "mlx", "latency_s": round(dt, 2)}
                    if err:
                        cell["error"] = err
                    elif resp and isinstance(resp.get("x"), (int, float)) \
                            and isinstance(resp.get("y"), (int, float)):
                        nx, ny = float(resp["x"]), float(resp["y"])
                        # mlx prompt returns 0-1 fractions of the image;
                        # convert to window-relative points via image dims
                        pt_x = nx * iw * sx
                        pt_y = ny * ih * sy
                        inside, dist = score_point(pt_x, pt_y, t, wb, args.tol)
                        cell.update(found=True, hit=inside, dist_pt=dist,
                                    raw=resp)
                    else:
                        cell["found"] = False
                        cell["raw"] = str(resp)[:120]
                    row["engines"].setdefault("mlx", {})[str(s)] = cell
                if "showui" in engines:
                    resp, dt, err = showui_ground(t["name"], img, args.mlx_url)
                    cell = {"engine": "showui", "latency_s": round(dt, 2)}
                    if err:
                        cell["error"] = err
                    elif resp and resp.get("found"):
                        nx, ny = resp.get("x", 0), resp.get("y", 0)
                        pt_x, pt_y = nx * wb["width"], ny * wb["height"]
                        inside, dist = score_point(pt_x, pt_y, t, wb, args.tol)
                        cell.update(found=True, hit=inside, dist_pt=dist)
                    else:
                        cell["found"] = False
                    row["engines"].setdefault("showui", {})[str(s)] = cell
                if "lfmc" in engines:
                    resp, dt, err = lfmc_ground(
                        t["name"], img, args.lfmc_url, iw, ih)
                    cell = {"engine": "lfmc", "latency_s": round(dt, 2)}
                    if err:
                        cell["error"] = err
                    elif resp and resp.get("found"):
                        nx, ny = resp.get("x", 0), resp.get("y", 0)
                        pt_x, pt_y = nx * wb["width"], ny * wb["height"]
                        inside, dist = score_point(pt_x, pt_y, t, wb, args.tol)
                        cell.update(found=True, hit=inside, dist_pt=dist)
                    else:
                        cell["found"] = False
                    row["engines"].setdefault("lfmc", {})[str(s)] = cell
                if "lfmcoreai" in engines:
                    resp, dt, err = lfmc_ground(
                        t["name"], img, args.coreai_url, iw, ih,
                        model=args.coreai_model, edge_pad=True, stream_early=True)
                    cell = {"engine": "lfmcoreai", "latency_s": round(dt, 2)}
                    if err:
                        cell["error"] = err
                    elif resp and resp.get("found"):
                        nx, ny = resp.get("x", 0), resp.get("y", 0)
                        pt_x, pt_y = nx * wb["width"], ny * wb["height"]
                        inside, dist = score_point(pt_x, pt_y, t, wb, args.tol)
                        cell.update(found=True, hit=inside, dist_pt=dist)
                    else:
                        cell["found"] = False
                    row["engines"].setdefault("lfmcoreai", {})[str(s)] = cell
                if "coreai" in engines:
                    resp, dt, err = coreai_ground(
                        t["name"], img, args.coreai_url, args.coreai_model)
                    cell = {"engine": "coreai", "latency_s": round(dt, 2)}
                    if err:
                        cell["error"] = err
                    elif resp and isinstance(resp.get("x"), (int, float)) \
                            and isinstance(resp.get("y"), (int, float)):
                        nx, ny = float(resp["x"]), float(resp["y"])
                        if nx <= 1 and ny <= 1:
                            pt_x, pt_y = nx * wb["width"], ny * wb["height"]
                        else:
                            pt_x, pt_y = nx * sx, ny * sy
                        inside, dist = score_point(pt_x, pt_y, t, wb, args.tol)
                        cell.update(found=True, hit=inside, dist_pt=dist,
                                    raw=resp)
                    else:
                        cell["found"] = False
                        cell["raw"] = str(resp)[:120]
                    row["engines"].setdefault("coreai", {})[str(s)] = cell
                if "uitars" in engines:
                    resp, dt, err = uitars_ground(t["name"], img, args.mlx_url)
                    cell = {"engine": "uitars", "latency_s": round(dt, 2)}
                    if err:
                        cell["error"] = err
                    elif resp and resp.get("found"):
                        nx, ny = resp.get("x", 0), resp.get("y", 0)
                        pt_x, pt_y = nx * wb["width"], ny * wb["height"]
                        inside, dist = score_point(pt_x, pt_y, t, wb, args.tol)
                        cell.update(found=True, hit=inside, dist_pt=dist)
                    else:
                        cell["found"] = False
                    row["engines"].setdefault("uitars", {})[str(s)] = cell
                if "fm" in engines:
                    resp, dt, err = fm_ground(t["name"], img, str(schema_path))
                    cell = {"engine": "fm", "latency_s": round(dt, 2)}
                    if err:
                        cell["error"] = err
                    elif resp and resp.get("found"):
                        nx, ny = resp.get("x", 0), resp.get("y", 0)
                        pt_x, pt_y = nx * wb["width"], ny * wb["height"]
                        inside, dist = score_point(pt_x, pt_y, t, wb, args.tol)
                        cell.update(found=True, hit=inside, dist_pt=dist,
                                    confidence=resp.get("confidence"),
                                    label=resp.get("label"))
                    else:
                        cell["found"] = False
                    row["engines"].setdefault("fm", {})[str(s)] = cell
            results.append(row)
            def fmt(eng):
                cells = row["engines"].get(eng, {})
                return " ".join(
                    f"{s}:" + ("HIT" if c.get("hit") else
                               ("miss" if c.get("found") else "nf"))
                    for s, c in cells.items())
            print(f"  {t['role']:<12} {t['name'][:36]:<38} "
                  f"ocr[{fmt('ocr')}] lfmc[{fmt('lfmc')}] "
                  f"showui[{fmt('showui')}] "
                  f"uitars[{fmt('uitars')}] coreai[{fmt('coreai')}] "
                  f"fm[{fmt('fm')}]")

    print("\n===== SUMMARY =====")
    for eng in engines:
        for s in scales:
            cells = [r["engines"].get(eng, {}).get(str(s), {})
                     for r in results]
            found = [c for c in cells if c.get("found")]
            hits = [c for c in found if c.get("hit")]
            lats = sorted(c.get("latency_s", 0) for c in cells)
            dists = sorted(c["dist_pt"] for c in hits)
            def pct(p, xs): return xs[min(len(xs) - 1, int(len(xs) * p))] if xs else 0
            print(f"{eng} maxSide={s}: n={len(cells)} located={len(found)} "
                  f"hit={len(hits)} ({100*len(hits)/max(len(cells),1):.0f}%) "
                  f"dist_med={pct(.5,dists)}pt lat_med={pct(.5,lats)}s")

    if args.out:
        Path(args.out).write_text(json.dumps(results, indent=1))
        print(f"wrote {args.out}")


if __name__ == "__main__":
    main()
