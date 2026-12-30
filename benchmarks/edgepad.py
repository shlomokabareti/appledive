"""Aspect-fit an image into a square canvas with edge-replicated borders.

Usage: edgepad.py <in> <out> [size]
PIL-only (no numpy). Output is `size`x`size` (default 1024), content centered,
borders filled by stretching the outermost edge rows/columns and corner pixels.
"""
import sys
from PIL import Image


def edge_pad(src: str, dst: str, size: int = 1024) -> None:
    img = Image.open(src).convert("RGB")
    w, h = img.size
    scale = min(size / w, size / h)
    nw, nh = max(1, round(w * scale)), max(1, round(h * scale))
    r = img.resize((nw, nh), Image.LANCZOS)

    ox, oy = (size - nw) // 2, (size - nh) // 2
    canvas = Image.new("RGB", (size, size))

    # Corner blocks first (1px corner colors stretched).
    for (sx, sy), (cx, cy) in [
        ((0, 0), (0, 0)),
        ((nw - 1, 0), (ox + nw, 0)),
        ((0, nh - 1), (0, oy + nh)),
        ((nw - 1, nh - 1), (ox + nw, oy + nh)),
    ]:
        cw = ox if cx == 0 else size - (ox + nw)
        ch = oy if cy == 0 else size - (oy + nh)
        if cw > 0 and ch > 0:
            canvas.paste(r.crop((sx, sy, sx + 1, sy + 1)).resize((cw, ch), Image.NEAREST), (cx, cy))

    # Edge strips (top/bottom full content width, left/right content height).
    if oy > 0:
        canvas.paste(r.crop((0, 0, nw, 1)).resize((nw, oy), Image.NEAREST), (ox, 0))
        canvas.paste(r.crop((0, nh - 1, nw, nh)).resize((nw, oy), Image.NEAREST), (ox, oy + nh))
    if ox > 0:
        canvas.paste(r.crop((0, 0, 1, nh)).resize((ox, nh), Image.NEAREST), (0, oy))
        canvas.paste(r.crop((nw - 1, 0, nw, nh)).resize((ox, nh), Image.NEAREST), (ox + nw, oy))

    canvas.paste(r, (ox, oy))
    canvas.save(dst)


if __name__ == "__main__":
    edge_pad(sys.argv[1], sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 1024)
