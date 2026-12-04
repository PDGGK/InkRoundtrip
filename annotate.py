#!/usr/bin/env python3
"""Draw positioned annotations onto data/<id>-overlay.png.

Run with Pillow (the server itself stays stdlib-only):

    uv run --with pillow python annotate.py p001 --text 120 300 "missing case n = 0" \
        --circle 100 280 520 360 --tick 900 300 --line 100 400 600 400
    uv run --with pillow python annotate.py p001 --json shapes.json
    uv run --with pillow python annotate.py p001 --grid      # the page PNG + coordinate grid
    uv run --with pillow python annotate.py p001 --clear     # remove all annotations

Shapes are kept in data/<id>-overlay.json and the PNG is re-rendered from that
list each time, so repeated calls ADD shapes (use --new to start over, --undo
to drop the last batch). Coordinates are page pixels: (0,0) top-left,
1400 x 2000, identical to data/<id>.png. Two runs on the same page at once are
serialised by a lock file (data/.tmp-overlay-<id>.lock), so no batch is lost.

Ink version: server.py bumps "rev" in data/<id>.json on every save. The overlay JSON
records "inkRev", the rev these annotations were made for; the server sends it as
X-Ink-Rev and the iPad app labels annotations made for an older version of the page.
By default inkRev is the page's rev when annotate.py runs. If the page may have been
written since you looked, pass the rev you looked at: --grid prints it, then
    ... annotate.py p001 --base-rev 7 --json shapes.json

JSON shape list (a list, or {"shapes": [...]}):
  {"type":"text",   "x":120, "y":300, "text":"line one\\nline two", "size":44, "color":"red"}
  {"type":"circle", "x0":100,"y0":280,"x1":520,"y1":360, "width":5}   (ellipse in a box)
  {"type":"ellipse", ...same as circle}
  {"type":"rect",   "x0":..,"y0":..,"x1":..,"y1":.., "width":4}
  {"type":"line",   "x0":..,"y0":..,"x1":..,"y1":.., "width":5}
  {"type":"arrow",  "x0":..,"y0":..,"x1":..,"y1":.., "width":5}       (head at x1,y1)
  {"type":"tick",   "x":900, "y":300, "size":60, "color":"green"}     (centre of the tick)
  {"type":"cross",  "x":900, "y":300, "size":50}
Colours: "red" (default), "green", "blue", "orange", or "#rrggbb".
"""

import argparse
import contextlib
import json
import math
import os
import shutil
import subprocess
import sys
import tempfile
import time

try:
    import fcntl
except ImportError:  # Windows
    fcntl = None
    import msvcrt

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:  # pragma: no cover
    sys.exit("annotate.py needs Pillow: uv run --with pillow python annotate.py ...")

HERE = os.path.dirname(os.path.abspath(__file__))
# Fonts with CJK coverage first, per system; INKROUNDTRIP_FONT overrides all of them.
_WINDIR = os.environ.get("WINDIR", r"C:\Windows")
FONT_CANDIDATES = [
    # macOS
    "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
    "/Library/Fonts/Arial Unicode.ttf",
    "/System/Library/Fonts/Hiragino Sans GB.ttc",
    "/System/Library/Fonts/STHeiti Medium.ttc",
    # Windows
    os.path.join(_WINDIR, "Fonts", "msyh.ttc"),
    os.path.join(_WINDIR, "Fonts", "msyh.ttf"),
    os.path.join(_WINDIR, "Fonts", "simhei.ttf"),
    os.path.join(_WINDIR, "Fonts", "arialuni.ttf"),
    # Linux
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/google-noto-cjk/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
    "/usr/share/fonts/wenquanyi/wqy-microhei/wqy-microhei.ttc",
]
# Latin-only last resorts, tried after fontconfig.
FALLBACK_FONTS = [
    os.path.join(_WINDIR, "Fonts", "arial.ttf"),
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/dejavu/DejaVuSans.ttf",
]
PAGE_W, PAGE_H = 1400, 2000
SS = 2  # supersampling factor for smooth edges

COLORS = {
    "red": (214, 40, 30),
    "green": (26, 150, 60),
    "blue": (30, 90, 200),
    "orange": (230, 120, 0),
}


def parse_color(c, default="red"):
    c = c or default
    if isinstance(c, (list, tuple)):
        return tuple(int(v) for v in c[:3])
    if c in COLORS:
        return COLORS[c]
    if isinstance(c, str) and c.startswith("#") and len(c) == 7:
        return tuple(int(c[i:i + 2], 16) for i in (1, 3, 5))
    raise ValueError("unknown colour %r" % (c,))


_font_cache = {}
_font_path = []  # [path or None], resolved once


def fontconfig_match():
    """Ask fontconfig (Linux, some BSDs) for a sans font that covers Chinese."""
    if not shutil.which("fc-match"):
        return None
    try:
        out = subprocess.run(["fc-match", "-f", "%{file}", "sans:lang=zh"],
                             capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return None
    return out if out and os.path.isfile(out) else None


def first_file(paths):
    return next((p for p in paths if p and os.path.isfile(p)), None)


def find_font():
    if not _font_path:
        env = os.environ.get("INKROUNDTRIP_FONT")
        if env and not os.path.isfile(env):
            print("warning: INKROUNDTRIP_FONT=%s does not exist; looking for a system font"
                  % env, file=sys.stderr)
        _font_path.append(first_file([env] + FONT_CANDIDATES) or fontconfig_match()
                          or first_file(FALLBACK_FONTS))
        if _font_path[0] is None:
            print("warning: no TrueType font found; text uses Pillow's built-in font, which has no "
                  "Chinese. Set INKROUNDTRIP_FONT to a .ttf/.ttc file.", file=sys.stderr)
    return _font_path[0]


def font(size):
    if size not in _font_cache:
        path = find_font()
        if path:
            _font_cache[size] = ImageFont.truetype(path, size)
        else:
            try:
                _font_cache[size] = ImageFont.load_default(size=size)  # Pillow >= 10.1
            except TypeError:
                _font_cache[size] = ImageFont.load_default()
    return _font_cache[size]


def page_rev(data_dir, pid):
    """The page's save counter ("rev" in data/<id>.json, kept by server.py); 0 if none yet."""
    try:
        with open(os.path.join(data_dir, pid + ".json"), encoding="utf-8") as f:
            doc = json.load(f)
        v = doc.get("rev") if isinstance(doc, dict) else None
        return v if isinstance(v, int) and not isinstance(v, bool) and v >= 0 else 0
    except (OSError, ValueError):
        return 0


def load_overlay_doc(path):
    try:
        with open(path, encoding="utf-8") as f:
            doc = json.load(f)
        return doc if isinstance(doc, dict) else {}
    except (OSError, ValueError):
        return {}


def page_size(data_dir, pid):
    try:
        with open(os.path.join(data_dir, pid + ".json"), encoding="utf-8") as f:
            doc = json.load(f)
        return int(doc.get("w") or PAGE_W), int(doc.get("h") or PAGE_H)
    except (OSError, ValueError):
        return PAGE_W, PAGE_H


def render(shapes, size):
    w, h = size
    img = Image.new("RGBA", (w * SS, h * SS), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    S = lambda v: float(v) * SS  # noqa: E731

    for sh in shapes:
        t = sh.get("type")
        rgb = parse_color(sh.get("color"))
        col = rgb + (255,)
        lw = max(1, int(round(float(sh.get("width", 5)) * SS)))
        if t == "image":
            # {"type":"image","x":..,"y":..,"path":"/abs/file.png"[,"w":width_in_page_px]}
            src = Image.open(sh["path"]).convert("RGBA")
            tw = float(sh.get("w", src.width))
            sc = tw / src.width
            src = src.resize((max(1, int(round(src.width * sc * SS))), max(1, int(round(src.height * sc * SS)))), Image.LANCZOS)
            img.alpha_composite(src, (int(S(sh["x"])), int(S(sh["y"]))))
            d = ImageDraw.Draw(img)
            continue
        if t == "text":
            size_px = int(round(float(sh.get("size", 44)) * SS))
            d.multiline_text((S(sh["x"]), S(sh["y"])), str(sh["text"]), font=font(size_px),
                             fill=col, spacing=int(size_px * 0.25))
        elif t in ("circle", "ellipse", "rect"):
            x0, x1 = sorted((S(sh["x0"]), S(sh["x1"])))
            y0, y1 = sorted((S(sh["y0"]), S(sh["y1"])))
            if t == "rect":
                d.rectangle((x0, y0, x1, y1), outline=col, width=lw)
            else:
                d.ellipse((x0, y0, x1, y1), outline=col, width=lw)
        elif t in ("line", "arrow"):
            p0, p1 = (S(sh["x0"]), S(sh["y0"])), (S(sh["x1"]), S(sh["y1"]))
            d.line((p0, p1), fill=col, width=lw)
            for p in (p0, p1):
                r = lw / 2
                d.ellipse((p[0] - r, p[1] - r, p[0] + r, p[1] + r), fill=col)
            if t == "arrow":
                ang = math.atan2(p1[1] - p0[1], p1[0] - p0[0])
                L = max(lw * 4, 18 * SS)
                for da in (math.radians(150), math.radians(-150)):
                    q = (p1[0] + L * math.cos(ang + da), p1[1] + L * math.sin(ang + da))
                    d.line((p1, q), fill=col, width=lw)
                    r = lw / 2
                    d.ellipse((q[0] - r, q[1] - r, q[0] + r, q[1] + r), fill=col)
        elif t in ("tick", "cross"):
            cx, cy = S(sh["x"]), S(sh["y"])
            sz = S(sh.get("size", 56))
            if t == "tick":
                pts = [(cx - sz * 0.5, cy), (cx - sz * 0.15, cy + sz * 0.38),
                       (cx + sz * 0.55, cy - sz * 0.45)]
                if "color" not in sh:
                    col = COLORS["green"] + (255,)
            else:
                pts = None
            if pts:
                d.line(pts, fill=col, width=lw, joint="curve")
                ends = pts
            else:
                a = sz * 0.42
                d.line(((cx - a, cy - a), (cx + a, cy + a)), fill=col, width=lw)
                d.line(((cx - a, cy + a), (cx + a, cy - a)), fill=col, width=lw)
                ends = [(cx - a, cy - a), (cx + a, cy + a), (cx - a, cy + a), (cx + a, cy - a)]
            r = lw / 2
            for p in ends:
                d.ellipse((p[0] - r, p[1] - r, p[0] + r, p[1] + r), fill=col)
        else:
            raise ValueError("unknown shape type %r" % (t,))

    # Downsample with premultiplied alpha so edges stay clean on any background.
    return img.convert("RGBa").resize((w, h), Image.LANCZOS).convert("RGBA")


def replace_file(src, dst):
    """os.replace, retried briefly on Windows, where it fails while another process
    (the server sending the file to the iPad, say) has dst open."""
    for attempt in range(40):
        try:
            os.replace(src, dst)
            return
        except PermissionError:
            if os.name != "nt" or attempt == 39:
                raise
            time.sleep(0.05)


def atomic_save_png(img, path):
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", suffix=".png", dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "wb") as f:
            img.save(f, "PNG", optimize=True)
            f.flush()
            os.fsync(f.fileno())
        replace_file(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def atomic_save_json(obj, path):
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", suffix=".json", dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(obj, f, ensure_ascii=False, indent=1)
            f.flush()
            os.fsync(f.fileno())
        replace_file(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


_held_locks = {}


def _lock_file(f):
    if fcntl:
        fcntl.flock(f.fileno(), fcntl.LOCK_EX)
        return
    f.seek(0)  # Windows: lock the first byte; it need not exist
    while True:
        try:
            msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
            return
        except OSError:
            time.sleep(0.05)


def _unlock_file(f):
    if fcntl:
        fcntl.flock(f.fileno(), fcntl.LOCK_UN)
    else:
        f.seek(0)
        msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 1)


@contextlib.contextmanager
def page_lock(data_dir, pid):
    """Exclusive lock for one page's overlay, across processes (two annotate.py runs at once
    must not drop each other's batch). Re-entrant within one process. The lock file
    data/.tmp-overlay-<id>.lock is never deleted, so every process locks the same inode."""
    path = os.path.join(os.path.abspath(data_dir), ".tmp-overlay-%s.lock" % pid)
    if path in _held_locks:
        _held_locks[path] += 1
        try:
            yield
        finally:
            _held_locks[path] -= 1
        return
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a+b") as f:
        _lock_file(f)
        _held_locks[path] = 1
        try:
            yield
        finally:
            del _held_locks[path]
            _unlock_file(f)


def load_batches(path):
    return load_overlay_doc(path).get("batches", [])


class StaleOverlayError(ValueError):
    """Adding a batch would mix annotations made for different page versions."""


def check_append(jpath, pid, ink_rev):
    """Raise StaleOverlayError if the stored annotations were made for another page rev.

    One inkRev covers every batch, so adding to marks made for another version would
    relabel those marks as current. Overlays from before inkRev was recorded are accepted."""
    old_rev = load_overlay_doc(jpath).get("inkRev")
    if old_rev is not None and old_rev != ink_rev:
        raise StaleOverlayError(
            "%s: the existing annotations were made for rev %s, these are for rev %s; "
            "start a fresh review with --new" % (pid, old_rev, ink_rev))


def write_overlay(pid, shapes, data_dir=None, new=False, preview=True, base_rev=None):
    """Add `shapes` (a list of dicts) to page `pid` and re-render its overlay PNG.

    Returns the overlay PNG path. new=True discards earlier annotations first.
    Without new=True, adding to annotations made for a different page rev raises
    StaleOverlayError (every batch shares one inkRev).
    base_rev = the page rev the annotations were made for (default: the page's rev now);
    it is stored as "inkRev" in the overlay JSON.
    """
    data_dir = os.path.abspath(data_dir or os.path.join(HERE, "data"))
    os.makedirs(data_dir, exist_ok=True)
    jpath = os.path.join(data_dir, pid + "-overlay.json")
    ppath = os.path.join(data_dir, pid + "-overlay.png")
    with page_lock(data_dir, pid):
        batches = [] if new else load_batches(jpath)
        ink_rev = page_rev(data_dir, pid) if base_rev is None else int(base_rev)
        if batches and shapes:
            check_append(jpath, pid, ink_rev)
        if shapes:
            batches.append(list(shapes))
        size = page_size(data_dir, pid)
        allshapes = [s for b in batches for s in b]
        img = render(allshapes, size)  # a bad shape raises here, before anything is written
        # PNG first, then the JSON with inkRev: a reader never pairs a newer inkRev with older shapes.
        atomic_save_png(img, ppath)
        atomic_save_json({"id": pid, "w": size[0], "h": size[1], "inkRev": ink_rev,
                          "batches": batches}, jpath)
        if preview:
            make_preview(data_dir, pid, img)
    return ppath


def make_preview(data_dir, pid, overlay):
    """data/<id>-preview.png = the page PNG with the overlay on top (for checking placement)."""
    base_path = os.path.join(data_dir, pid + ".png")
    if not os.path.exists(base_path):
        return None
    base = Image.open(base_path).convert("RGBA")
    if base.size != overlay.size:
        overlay = overlay.resize(base.size, Image.LANCZOS)
    out = Image.alpha_composite(base, overlay).convert("RGB")
    path = os.path.join(data_dir, pid + "-preview.png")
    atomic_save_png(out, path)
    return path


def make_grid(data_dir, pid):
    """data/<id>-grid.png = the page PNG with a light labelled grid every 100 px."""
    base_path = os.path.join(data_dir, pid + ".png")
    size = page_size(data_dir, pid)
    base = (Image.open(base_path).convert("RGBA") if os.path.exists(base_path)
            else Image.new("RGBA", size, (255, 255, 255, 255)))
    layer = Image.new("RGBA", base.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    f = font(18)
    w, h = base.size
    for x in range(0, w, 50):
        major = x % 100 == 0
        d.line(((x, 0), (x, h)), fill=(40, 120, 255, 70 if major else 28), width=1)
        if major and x:
            for y in range(0, h, 500):
                d.text((x + 3, y + 3), str(x), font=f, fill=(40, 100, 230, 200))
    for y in range(0, h, 50):
        major = y % 100 == 0
        d.line(((0, y), (w, y)), fill=(40, 120, 255, 70 if major else 28), width=1)
        if major and y:
            for x in range(0, w, 500):
                d.text((x + 3, y + 3), str(y), font=f, fill=(230, 80, 40, 200))
    out = Image.alpha_composite(base, layer).convert("RGB")
    path = os.path.join(data_dir, pid + "-grid.png")
    atomic_save_png(out, path)
    return path


def main(argv=None):
    ap = argparse.ArgumentParser(description="Write annotations to data/<id>-overlay.png")
    ap.add_argument("id", help="page id, e.g. p001")
    ap.add_argument("--data", default=os.path.join(HERE, "data"), help="data directory")
    ap.add_argument("--json", help="JSON file with a shape list (or {\"shapes\": [...]})")
    ap.add_argument("--color", default="red", help="colour for shapes given by flags (default red)")
    ap.add_argument("--size", type=float, default=44, help="text size in page px (default 44)")
    ap.add_argument("--width", type=float, default=5, help="line width in page px (default 5)")
    ap.add_argument("--text", nargs=3, action="append", metavar=("X", "Y", "TEXT"))
    ap.add_argument("--circle", nargs=4, type=float, action="append", metavar=("X0", "Y0", "X1", "Y1"))
    ap.add_argument("--rect", nargs=4, type=float, action="append", metavar=("X0", "Y0", "X1", "Y1"))
    ap.add_argument("--line", nargs=4, type=float, action="append", metavar=("X0", "Y0", "X1", "Y1"))
    ap.add_argument("--arrow", nargs=4, type=float, action="append", metavar=("X0", "Y0", "X1", "Y1"))
    ap.add_argument("--tick", nargs=2, type=float, action="append", metavar=("X", "Y"))
    ap.add_argument("--cross", nargs=2, type=float, action="append", metavar=("X", "Y"))
    ap.add_argument("--new", action="store_true", help="discard earlier annotations on this page first")
    ap.add_argument("--undo", action="store_true", help="drop the most recent batch of annotations")
    ap.add_argument("--clear", action="store_true", help="remove this page's overlay entirely")
    ap.add_argument("--grid", action="store_true", help="write data/<id>-grid.png to read coordinates")
    ap.add_argument("--no-preview", action="store_true", help="skip data/<id>-preview.png")
    ap.add_argument("--base-rev", type=int, metavar="REV",
                    help="page rev you looked at (printed by --grid); default: the page's rev now")
    a = ap.parse_args(argv)

    pid = a.id
    if not (pid.startswith("p") and pid[1:].isdigit() and len(pid) >= 4):
        ap.error("page id looks like p001")
    data_dir = os.path.abspath(a.data)
    ppath = os.path.join(data_dir, pid + "-overlay.png")
    jpath = os.path.join(data_dir, pid + "-overlay.json")

    if a.grid:
        print(make_grid(data_dir, pid))
        print("rev", page_rev(data_dir, pid), "(pass --base-rev with this when you annotate)")
    if a.base_rev is not None:
        now = page_rev(data_dir, pid)
        if a.base_rev < 0:
            ap.error("--base-rev must be >= 0")
        if now > a.base_rev:
            print("warning: %s was saved again after rev %d (now rev %d); the app will label "
                  "these annotations as made for an older version" % (pid, a.base_rev, now),
                  file=sys.stderr)

    if a.clear:
        with page_lock(data_dir, pid):
            for p in (ppath, jpath, os.path.join(data_dir, pid + "-preview.png")):
                if os.path.dirname(p) == data_dir and os.path.exists(p):
                    os.remove(p)
        print("cleared", pid)
        return

    shapes = []
    if a.json:
        with open(a.json, encoding="utf-8") as f:
            doc = json.load(f)
        shapes.extend(doc["shapes"] if isinstance(doc, dict) else doc)
    base = {"color": a.color}
    for x, y, txt in a.text or []:
        shapes.append(dict(base, type="text", x=float(x), y=float(y),
                           text=txt.replace("\\n", "\n"), size=a.size))
    for kind in ("circle", "rect", "line", "arrow"):
        for x0, y0, x1, y1 in getattr(a, kind) or []:
            shapes.append(dict(base, type=kind, x0=x0, y0=y0, x1=x1, y1=y1, width=a.width))
    for x, y in a.tick or []:
        s = {"type": "tick", "x": x, "y": y, "width": a.width + 1, "size": 60}
        if a.color != "red":
            s["color"] = a.color
        shapes.append(s)
    for x, y in a.cross or []:
        shapes.append(dict(base, type="cross", x=x, y=y, width=a.width + 1, size=50))

    with page_lock(data_dir, pid):  # undo + add run as one step for other annotate.py runs
        if a.undo and shapes and not a.new:
            # Check before undoing, so a refused add does not leave a half-done change.
            ink_rev = page_rev(data_dir, pid) if a.base_rev is None else a.base_rev
            try:
                check_append(jpath, pid, ink_rev)
            except StaleOverlayError as e:
                sys.exit("error: %s" % e)
        if a.undo:
            old_doc = load_overlay_doc(jpath)
            batches = old_doc.get("batches", [])
            if batches:
                batches.pop()
            size = page_size(data_dir, pid)
            img = render([s for b in batches for s in b], size)
            out = {"id": pid, "w": size[0], "h": size[1], "batches": batches}
            if "inkRev" in old_doc:
                out["inkRev"] = old_doc["inkRev"]   # what is left was made for the same version
            atomic_save_png(img, ppath)
            atomic_save_json(out, jpath)
            if not a.no_preview:
                make_preview(data_dir, pid, img)
            print(ppath)
            if not shapes:
                return

        if shapes or a.new:
            try:
                print(write_overlay(pid, shapes, data_dir, new=a.new, preview=not a.no_preview,
                                    base_rev=a.base_rev))
            except StaleOverlayError as e:
                sys.exit("error: %s" % e)
            print("inkRev", load_overlay_doc(jpath).get("inkRev"))
        elif not (a.grid or a.undo):
            ap.error("nothing to draw: give --json or shape flags")


if __name__ == "__main__":
    main()
