"""The TV wallpaper: rank frames of the media library, roll one, render it at 4K.

  index   nightly: decode each new video once at 2 fps, keep the sharpest frame
          of every shot and score it (CLIP ViT-L/14, LAION aesthetic head)
  roll    pick a show, each equally likely, then one of its best frames;
          render it through mpv's upscaling shaders and set it in Noctalia
  nope    ban the current frame, push down look-alikes in every show, roll
  sheet   contact sheets of each show's pool, for tuning the config
  selftest

Vibecoded (AI-written, reviewed only by testing it on the TV).
"""
import argparse
import hashlib
import itertools
import json
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont, ImageOps

# Not $XDG_STATE_HOME: the nightly index runs as a system unit, where the
# session's environment is not set, and both sides must find the same files.
STATE = Path.home() / ".local/state/tv-wallpaper"
VIDEO = {".mkv", ".mp4", ".m4v"}
HDR = {"smpte2084", "arib-std-b67"}
THUMB_W = 448
FPS = 2
# Mean grey difference (0-255) between frames half a second apart that counts
# as a cut. Long takes are split as well, so a slow pan gets more than one try.
CUT = 12.0
MAX_SHOT = 16
RENDER = (3840, 2160)


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def show_name(source):
    return Path(source["path"]).name.split(" (")[0]


def videos(root):
    return sorted(p for p in Path(root).rglob("*") if p.suffix.lower() in VIDEO and p.is_file())


def probe(path):
    out = run(["ffprobe", "-v", "error", "-select_streams", "v:0",
               "-show_entries", "stream=width,height,color_transfer:format=duration",
               "-of", "json", str(path)], check=True).stdout
    j = json.loads(out)
    s = j["streams"][0]
    return float(j["format"]["duration"]), s["width"], s["height"], s.get("color_transfer", "")


def crop_union(boxes, w, h):
    """The picture area (w, h, x, y) covering every cropdetect box, or None if
    there are no bars to cut."""
    if not boxes:
        return None
    x0, y0 = min(b[2] for b in boxes), min(b[3] for b in boxes)
    x1, y1 = max(b[2] + b[0] for b in boxes), max(b[3] + b[1] for b in boxes)
    area = (x1 - x0) * (y1 - y0)
    # Under half the frame means every sample was a dark scene, not bars.
    if area >= 0.97 * w * h or area < 0.5 * w * h:
        return None
    return (x1 - x0, y1 - y0, x0, y0)


def detect_crop(path, duration, w, h):
    # Scope films carry black bars in the frame itself; sample three points so
    # one dark scene does not cut into the picture.
    boxes = []
    for at in (0.3, 0.5, 0.7):
        err = run(["ffmpeg", "-nostdin", "-ss", str(duration * at), "-i", str(path),
                   "-frames:v", "10", "-vf", "cropdetect=round=2", "-f", "null", "-"]).stderr
        found = re.findall(r"crop=(\d+):(\d+):(\d+):(\d+)", err)
        if found:
            boxes.append(tuple(map(int, found[-1])))
    return crop_union(boxes, w, h)


def tonemap(transfer):
    if transfer not in HDR:
        return ""
    # HDR (PQ/HLG) read as SDR is grey and flat; CLIP should see what we show.
    return (f"zscale=tin={transfer}:pin=bt2020:min=bt2020nc:t=linear:npl=100,format=gbrpf32le,"
            "zscale=p=bt709,tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,")


def decode(path, w, h, transfer, vaapi):
    """Yield (seconds, HxWx3 uint8) at FPS, THUMB_W wide."""
    tw, th = THUMB_W, round(THUMB_W * h / w / 2) * 2
    fmt = "p010" if transfer in HDR else "nv12"
    hw = ["-hwaccel", "vaapi", "-hwaccel_device", vaapi, "-hwaccel_output_format", "vaapi"]
    tail = f"{tonemap(transfer)}format=rgb24"
    # The GPU decodes and scales at ~19x realtime for almost no CPU; the CPU
    # chain is the fallback for files or setups vaapi cannot handle.
    chains = [(hw, f"fps={FPS},scale_vaapi=w={tw}:h={th}:format={fmt},hwdownload,format={fmt},{tail}"),
              ([], f"fps={FPS},scale={tw}:{th},{tail}")]
    size = tw * th * 3
    for pre, vf in chains:
        with tempfile.TemporaryFile() as err:
            p = subprocess.Popen(["ffmpeg", "-v", "error", "-nostdin", *pre, "-i", str(path),
                                  "-vf", vf, "-f", "rawvideo", "-"],
                                 stdout=subprocess.PIPE, stderr=err)
            n = 0
            while len(buf := p.stdout.read(size)) == size:
                yield n / FPS, np.frombuffer(buf, np.uint8).reshape(th, tw, 3)
                n += 1
            p.stdout.close()
            if p.wait() == 0:
                return
            err.seek(0)
            msg = err.read().decode(errors="replace")[-500:]
            if n:
                raise RuntimeError(f"ffmpeg failed after {n} frames: {msg}")
    raise RuntimeError(f"ffmpeg failed: {msg}")


def cropped(frames, crop, w, h):
    if crop is None:
        yield from frames
        return
    cw, ch, cx, cy = crop
    for t, rgb in frames:
        th, tw = rgb.shape[:2]
        yield t, rgb[round(cy * th / h):round((cy + ch) * th / h), round(cx * tw / w):round((cx + cw) * tw / w)]


def measure(rgb):
    """(grey 8x8 block means for cut detection, sharpness, mean luma)."""
    g = rgb.astype(np.float32) @ np.array([0.2126, 0.7152, 0.0722], np.float32)
    lap = 4 * g[1:-1, 1:-1] - g[:-2, 1:-1] - g[2:, 1:-1] - g[1:-1, :-2] - g[1:-1, 2:]
    bh, bw = g.shape[0] // 8, g.shape[1] // 8
    blocks = g[:bh * 8, :bw * 8].reshape(bh, 8, bw, 8).mean((1, 3))
    return blocks, float(lap.var()), float(g.mean())


def shots(frames):
    """Yield (t, rgb, sharpness, luma): the sharpest frame of each shot."""
    best, prev, length = None, None, 0
    for t, rgb in frames:
        blocks, sharp, luma = measure(rgb)
        if prev is None or np.abs(blocks - prev).mean() > CUT or length >= MAX_SHOT:
            # A shot of one frame is a flash or a cut mid-dissolve.
            if best and length >= 2:
                yield best
            best, length = None, 0
        prev = blocks
        length += 1
        if best is None or sharp > best[2]:
            best = (t, rgb, sharp, luma)
    if best and length >= 2:
        yield best


class Scorer:
    def __init__(self, cfg):
        import open_clip
        import torch
        self.torch = torch
        name = "ViT-L-14-quickgelu"
        self.model, _, self.pre = open_clip.create_model_and_transforms(name, pretrained=cfg["clip"])
        self.model.eval()
        self.tokenize = open_clip.get_tokenizer(name)
        sd = torch.load(cfg["aesthetic"], map_location="cpu", weights_only=True)
        # LAION's head is five Linear layers with nothing between them, so it
        # folds into one dot product.
        w = b = None
        for i in (0, 2, 4, 6, 7):
            W, B = sd[f"layers.{i}.weight"].double(), sd[f"layers.{i}.bias"].double()
            w, b = (W, B) if w is None else (W @ w, W @ b + B)
        self.aes_w, self.aes_b = w[0].float().numpy(), float(b[0])

    def images(self, paths, batch=16):
        """(L2-normalised embeddings, aesthetic scores)."""
        out = [np.zeros((0, 768), np.float32)]
        with self.torch.no_grad():
            for i in range(0, len(paths), batch):
                x = self.torch.stack([self.pre(Image.open(p).convert("RGB")) for p in paths[i:i + batch]])
                e = self.model.encode_image(x)
                out.append((e / e.norm(dim=-1, keepdim=True)).numpy())
        emb = np.concatenate(out)
        return emb, emb @ self.aes_w + self.aes_b

    def texts(self, prompts):
        with self.torch.no_grad():
            e = self.model.encode_text(self.tokenize(prompts))
            return (e / e.norm(dim=-1, keepdim=True)).numpy()


_scorer = None


def scorer(cfg):
    global _scorer
    if _scorer is None:
        _scorer = Scorer(cfg)
    return _scorer


def text_emb(cfg, prompts):
    if not prompts:
        return np.zeros((0, 768), np.float32)
    path = STATE / "text" / (hashlib.sha1("\n".join([cfg["clip"], *prompts]).encode()).hexdigest() + ".npy")
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        np.save(path, scorer(cfg).texts(prompts))
    return np.load(path)


def index_dir(path):
    return STATE / "index" / hashlib.sha1(str(path).encode()).hexdigest()[:16]


def stamp(path):
    st = path.stat()
    return [st.st_size, int(st.st_mtime)]


def is_indexed(path):
    try:
        return json.loads((index_dir(path) / "meta.json").read_text())["stamp"] == stamp(path)
    except (OSError, ValueError, KeyError):
        return False


def index_file(cfg, path, source):
    d = index_dir(path)
    shutil.rmtree(d, ignore_errors=True)
    (d / "thumbs").mkdir(parents=True)
    duration, w, h, transfer = probe(path)
    crop = detect_crop(path, duration, w, h)
    frames = []
    for i, (t, rgb, sharp, luma) in enumerate(shots(cropped(decode(path, w, h, transfer, cfg["vaapi"]), crop, w, h))):
        Image.fromarray(rgb).save(d / "thumbs" / f"{i}.jpg", quality=90)
        frames.append({"t": round(t, 2), "sharp": round(sharp, 1), "luma": round(luma, 1)})
    emb, aes = scorer(cfg).images([d / "thumbs" / f"{i}.jpg" for i in range(len(frames))])
    np.save(d / "emb.npy", emb.astype(np.float16))
    for f, a in zip(frames, aes):
        f["aes"] = round(float(a), 3)
    meta = {"path": str(path), "source": source["path"], "stamp": stamp(path), "duration": duration,
            "size": [w, h], "crop": crop, "frames": frames}
    # Written last: a meta.json means the file is done, so a killed run resumes.
    (d / "meta.tmp").write_text(json.dumps(meta))
    (d / "meta.tmp").rename(d / "meta.json")
    return len(frames)


def index(cfg):
    per_source = []
    for source in cfg["sources"]:
        files = videos(source["path"])
        random.shuffle(files)
        per_source.append([(f, source) for f in files])
    todo = [x for x in itertools.chain(*itertools.zip_longest(*per_source)) if x]
    known = {str(f) for f, _ in todo}
    # Only prune with the library mounted: an empty listing is a missing disk.
    if known:
        for meta in (STATE / "index").glob("*/meta.json"):
            if json.loads(meta.read_text())["path"] not in known:
                shutil.rmtree(meta.parent)
    # Round-robin across shows, so each one gets a ranked pool early.
    for path, source in todo:
        if is_indexed(path):
            continue
        t0 = time.monotonic()
        try:
            n = index_file(cfg, path, source)
        except (subprocess.CalledProcessError, RuntimeError, OSError, ValueError, KeyError) as e:
            print(f"skipped {path}: {e}", file=sys.stderr)
            continue
        print(f"{path.name}: {n} shots in {time.monotonic() - t0:.0f}s", flush=True)


def softmax(x):
    e = np.exp(x - x.max(1, keepdims=True))
    return e / e.sum(1, keepdims=True)


def rank(emb, aes, luma, good, bad, bans, kind, cfg):
    """Scores (-inf = never) and the indices of the pool, best first."""
    score = aes.astype(np.float64)
    if len(good):
        # CLIP's own logit scale; "good" is the probability mass on the good
        # descriptions when every description competes for the frame.
        p = softmax(100 * emb @ np.concatenate([good, bad]).T)
        score = score + kind["prompt_weight"] * p[:, :len(good)].sum(1)
    score[luma < cfg["min_luma"]] = -np.inf
    if len(bans):
        sim = (emb @ bans.T).max(1)
        start = cfg["ban_from"]
        score -= cfg["ban_weight"] * np.clip((sim - start) / (1 - start), 0, 1)
        score[sim > 0.98] = -np.inf
    taken = []
    for i in np.argsort(-score, kind="stable"):
        if len(taken) == kind["pool"] or not np.isfinite(score[i]):
            break
        # Near-duplicates: the same shot twice, an intro in every episode.
        if taken and (emb[taken] @ emb[i]).max() > cfg["distinct"]:
            continue
        taken.append(int(i))
    return score, taken


def load_bans():
    try:
        return json.loads((STATE / "bans.json").read_text())
    except (OSError, ValueError):
        return []


def pool(cfg, source, bans):
    """The show's best frames: dicts with path, t, crop, size, score, aes, emb, thumb."""
    rows, embs = [], []
    banned = {(b["path"], b["t"]) for b in bans}
    for meta_path in sorted((STATE / "index").glob("*/meta.json")):
        meta = json.loads(meta_path.read_text())
        if meta["source"] != source["path"]:
            continue
        emb = np.load(meta_path.parent / "emb.npy").astype(np.float32)
        for i, f in enumerate(meta["frames"]):
            if (meta["path"], f["t"]) in banned:
                continue
            rows.append({"path": meta["path"], "t": f["t"], "crop": meta["crop"], "size": meta["size"],
                         "aes": f["aes"], "luma": f["luma"], "thumb": str(meta_path.parent / "thumbs" / f"{i}.jpg")})
            embs.append(emb[i])
    if not rows:
        return []
    emb = np.stack(embs)
    kind = cfg["kinds"][source["kind"]]
    ban_emb = np.array([b["emb"] for b in bans if b.get("emb")], np.float32).reshape(-1, 768)
    score, taken = rank(emb, np.array([r["aes"] for r in rows]), np.array([r["luma"] for r in rows]),
                        text_emb(cfg, kind["good"]), text_emb(cfg, kind["bad"]), ban_emb, kind, cfg)
    return [{**rows[i], "score": float(score[i]), "emb": emb[i]} for i in taken]


def fallback(cfg, source):
    """Until a show is indexed: a random moment that is not too dark."""
    files = videos(source["path"])
    for _ in range(5 if files else 0):
        path = random.choice(files)
        try:
            duration, w, h, _ = probe(path)
        except (subprocess.CalledProcessError, ValueError, KeyError):
            continue
        # Past the intro, before the credits.
        t = round(duration * random.uniform(0.1, 0.85), 2)
        grey = subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-ss", str(t), "-i", str(path), "-frames:v", "1",
                               "-vf", "scale=64:-2,format=gray", "-f", "rawvideo", "-"], capture_output=True).stdout
        if grey and np.frombuffer(grey, np.uint8).mean() >= cfg["min_luma"]:
            return {"path": str(path), "t": t, "crop": detect_crop(path, duration, w, h), "size": [w, h], "emb": None}
    return None


def render(cfg, kind, pick):
    """The frame at RENDER size through the kind's shaders, as a jpg path."""
    STATE.mkdir(parents=True, exist_ok=True)
    # A new name each roll: Noctalia may still be reading the old file.
    out = STATE / f"{time.time_ns()}.jpg"
    with tempfile.TemporaryDirectory(dir=STATE) as tmp:
        cmd = ["mpv", "--no-config", "--msg-level=all=error", "--profile=high-quality", "--hwdec=no",
               "--audio=no", "--sub=no", f"--start={pick['t']}", "--frames=1",
               # Fill the screen like Noctalia would, instead of pillarboxing.
               "--panscan=1",
               # Offscreen on the GPU: a still has no frame budget, so the heavy
               # shader variants that drop frames in playback are fine here.
               f"--vf=gpu=api=vulkan:w={RENDER[0]}:h={RENDER[1]}",
               "--vo=image", "--vo-image-format=jpg", "--vo-image-jpeg-quality=95", f"--vo-image-outdir={tmp}"]
        if kind["shaders"]:
            cmd.append("--glsl-shaders=" + ":".join(kind["shaders"]))
        if pick["crop"]:
            w, h, x, y = pick["crop"]
            cmd.append(f"--video-crop={w}x{h}+{x}+{y}")
        try:
            r = run([*cmd, pick["path"]], timeout=180)
            print(r.stderr, end="", file=sys.stderr)
        except subprocess.TimeoutExpired:
            print("mpv timed out", file=sys.stderr)
        made = sorted(Path(tmp).glob("*.jpg"))
        if not made:
            return None
        made[0].rename(out)
    return out


def set_wallpaper(path):
    for _ in range(30):
        if run(["noctalia", "msg", "status"]).returncode == 0:
            break
        time.sleep(1)
    subprocess.run(["noctalia", "msg", "wallpaper-set", str(path)], check=True)
    for old in STATE.glob("*.jpg"):
        if old != path:
            old.unlink()


def roll(cfg):
    bans = load_bans()
    try:
        recent = json.loads((STATE / "recent.json").read_text())
    except (OSError, ValueError):
        recent = []
    sources = cfg["sources"][:]
    # The show first, each equally likely: the ranking only decides which of
    # a show's frames come up, never how often the show does.
    random.shuffle(sources)
    for source in sources:
        cands = pool(cfg, source, bans)
        fresh = [c for c in cands if [c["path"], c["t"]] not in recent]
        pick = random.choice(fresh or cands) if cands else fallback(cfg, source)
        if not pick:
            continue
        out = render(cfg, cfg["kinds"][source["kind"]], pick)
        if not out:
            continue
        set_wallpaper(out)
        print(f"{pick['path']} at {pick['t']}s" + (f", score {pick['score']:.2f}" if "score" in pick else ""))
        emb = pick["emb"]
        current = {"path": pick["path"], "t": pick["t"], "emb": None if emb is None else emb.round(4).tolist()}
        (STATE / "current.json").write_text(json.dumps(current))
        (STATE / "recent.json").write_text(json.dumps(([[pick["path"], pick["t"]]] + recent)[:30]))
        return
    sys.exit("tv-wallpaper: no frame")


def nope(cfg):
    try:
        current = json.loads((STATE / "current.json").read_text())
    except (OSError, ValueError):
        current = None
    if current:
        (STATE / "bans.json").write_text(json.dumps(load_bans() + [current]))
    roll(cfg)


def sheet(cfg, out):
    out.mkdir(parents=True, exist_ok=True)
    bans = load_bans()
    font = ImageFont.load_default(size=18)
    tw, th, cols = 448, 252, 6
    for source in cfg["sources"]:
        cands = pool(cfg, source, bans)
        if not cands:
            print(f"{show_name(source)}: not indexed yet")
            continue
        img = Image.new("RGB", (cols * tw, -(-len(cands) // cols) * th))
        draw = ImageDraw.Draw(img)
        for k, c in enumerate(cands):
            x, y = k % cols * tw, k // cols * th
            img.paste(ImageOps.fit(Image.open(c["thumb"]).convert("RGB"), (tw, th)), (x, y))
            episode = re.search(r"S\d+E\d+", c["path"])
            label = f"{k + 1}  {c['score']:.2f} (aes {c['aes']:.2f})  {episode[0] if episode else ''} {c['t']:.0f}s"
            draw.text((x + 6, y + 4), label, font=font, fill="white", stroke_width=2, stroke_fill="black")
        dest = out / f"{show_name(source)}.jpg"
        img.save(dest, quality=85)
        print(dest)


def selftest():
    assert crop_union([], 1920, 1080) is None
    assert crop_union([(1920, 800, 0, 140), (1920, 810, 0, 136)], 1920, 1080) == (1920, 810, 0, 136)
    assert crop_union([(1920, 1080, 0, 0)], 1920, 1080) is None
    assert crop_union([(200, 100, 800, 500)], 1920, 1080) is None

    rng = np.random.default_rng(0)
    a = rng.integers(0, 255, (64, 112, 3), dtype=np.uint8)
    b = rng.integers(150, 255, (64, 112, 3), dtype=np.uint8)  # a brighter shot
    blur = (a // 2 + 64).astype(np.uint8)  # a with half the contrast
    frames = [(0.0, blur), (0.5, a), (1.0, blur), (1.5, b), (2.0, b), (2.5, a)]
    got = [(t, sharp > 0) for t, _, sharp, _ in shots(frames)]
    # Shot one (a, blur) keeps the sharp frame; shot two (b, b); the lone last
    # frame is a flash and dropped.
    assert [t for t, _ in got] == [0.5, 1.5], got

    emb = np.eye(4, dtype=np.float32)
    emb[1] = emb[0]  # a duplicate of frame 0
    kind = {"pool": 3, "prompt_weight": 0.0}
    cfg = {"min_luma": 40, "ban_from": 0.8, "ban_weight": 3.0, "distinct": 0.9}
    aes, luma = np.array([5.0, 4.9, 4.0, 3.0]), np.array([100, 100, 100, 10])
    none = np.zeros((0, 4), np.float32)
    _, taken = rank(emb, aes, luma, none, none, none, kind, cfg)
    assert taken == [0, 2], taken  # duplicate skipped, dark frame never
    score, taken = rank(emb, aes, luma, none, none, emb[2:3], kind, cfg)
    assert taken == [0] and score[2] == -np.inf, (taken, score)
    look = np.array([[0.0, 0.0, 0.9, np.sqrt(1 - 0.81)]], np.float32)
    score, _ = rank(emb, aes, luma, none, none, look, kind, cfg)
    assert abs(score[2] - (4.0 - 3.0 * 0.5)) < 1e-5, score  # sim 0.9: half the penalty
    print("ok")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", type=Path, help="settings json (later ones win, for trying edits)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("index", "roll", "nope", "selftest"):
        sub.add_parser(name)
    sub.add_parser("sheet").add_argument("out", type=Path, nargs="?", default=STATE / "sheets")
    args = ap.parse_args()
    if args.cmd == "selftest":
        return selftest()
    cfg = json.loads(args.config.read_text())
    if args.cmd == "sheet":
        return sheet(cfg, args.out)
    {"index": index, "roll": roll, "nope": nope}[args.cmd](cfg)


if __name__ == "__main__":
    main()
