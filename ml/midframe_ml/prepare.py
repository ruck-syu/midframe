"""Turn videos into training triplets (frame a, middle frame b, frame c).

The model sees a and c and must produce b. A triplet is kept only if it contains real, continuous
motion: no repeated frames (anime drawn on twos, freezes), no scene cut, and not static (a small
fraction of static triplets is kept so the model learns to leave still content alone).

Frames are decoded with ffmpeg, scaled to `width` (default 960, roughly the resolution Midframe
runs the model at), and saved as 4:4:4 JPEG q92. A manifest.jsonl lists every triplet.

    python -m midframe_ml.prepare --video film.mkv --name sintel --content animation --out data/triplets
"""
from __future__ import annotations

import argparse
import json
import random
import subprocess
from pathlib import Path

import numpy as np
from PIL import Image

DUP_THRESHOLD = 0.6 / 255      # mean abs diff below this: repeated frame
CUT_THRESHOLD = 0.18           # thumbnail mean abs diff above this: scene cut
STATIC_THRESHOLD = 1.5 / 255   # a→c change below this: (almost) static
KEEP_STATIC = 0.08             # fraction of static triplets kept


def probe(video: Path) -> tuple[int, int, float, int]:
    out = subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0",
        "-show_entries", "stream=width,height,r_frame_rate,nb_frames:format=duration", "-of", "json", str(video)])
    j = json.loads(out)
    s = j["streams"][0]
    num, den = s["r_frame_rate"].split("/")
    fps = float(num) / float(den)
    # Some containers (MKV) don't store a frame count; derive it from the duration.
    total = int(s.get("nb_frames") or 0) or int(float(j.get("format", {}).get("duration") or 0) * fps)
    return int(s["width"]), int(s["height"]), fps, total


def frames(video: Path, width: int):
    """Yields (index, HxWx3 uint8) frames scaled to `width` (height rounded to even)."""
    w0, h0, _, _ = probe(video)
    height = int(round(h0 * width / w0 / 2)) * 2
    proc = subprocess.Popen(
        ["ffmpeg", "-v", "error", "-i", str(video), "-vf", f"scale={width}:{height}:flags=area",
         "-pix_fmt", "rgb24", "-f", "rawvideo", "-"], stdout=subprocess.PIPE)
    size = width * height * 3
    i = 0
    try:
        while True:
            buf = proc.stdout.read(size)
            if len(buf) < size:
                break
            yield i, np.frombuffer(buf, np.uint8).reshape(height, width, 3)
            i += 1
    finally:
        if proc.poll() is None:
            proc.kill()        # stopped early (--max-frames): don't let ffmpeg complain about the pipe
        proc.stdout.close()
        proc.wait()


def thumb(f: np.ndarray) -> np.ndarray:
    h, w, _ = f.shape
    return f[: h - h % 8, : w - w % 8].reshape(h // 8, 8, w // 8, 8, 3).mean((1, 3)) / 255.0


def mad(a: np.ndarray, b: np.ndarray) -> float:
    return float(np.abs(a.astype(np.int16) - b.astype(np.int16)).mean() / 255.0)


def prepare(video: Path, name: str, content: str, out: Path, width: int, gaps: list[int],
            stride: int, val_fraction: float, seed: int, max_frames: int = 0) -> dict:
    rng = random.Random(seed)
    _, _, fps, total = probe(video)
    if max_frames:
        total = min(total, max_frames)
    val_start = int(total * (1 - val_fraction)) if total else None
    span = 2 * max(gaps)
    window: list[tuple[int, np.ndarray, np.ndarray]] = []
    stats = {"kept": 0, "dup": 0, "cut": 0, "static": 0}
    out_dir = out / name
    out_dir.mkdir(parents=True, exist_ok=True)
    manifest = (out / "manifest.jsonl").open("a")

    for i, f in frames(video, width):
        if max_frames and i >= max_frames:
            break
        window.append((i, f, thumb(f)))
        if len(window) > span + 1:
            window.pop(0)
        if len(window) < span + 1:
            continue
        start = window[0][0]
        if start % stride:
            continue
        for g in gaps:
            (ia, fa, ta), (ib, fb, tb), (ic, fc, tc) = window[0], window[g], window[2 * g]
            # Every consecutive pair inside the triplet must change (no held frames)...
            pairs = [window[k] for k in range(0, 2 * g + 1)]
            if any(mad(pairs[k][1], pairs[k + 1][1]) < DUP_THRESHOLD for k in range(len(pairs) - 1)):
                stats["dup"] += 1
                continue
            # ...and there must be no scene cut anywhere in it.
            if any(np.abs(pairs[k][2] - pairs[k + 1][2]).mean() > CUT_THRESHOLD for k in range(len(pairs) - 1)):
                stats["cut"] += 1
                continue
            if mad(fa, fc) < STATIC_THRESHOLD and rng.random() > KEEP_STATIC:
                stats["static"] += 1
                continue
            split = "val" if val_start is not None and ia >= val_start else "train"
            base = f"{ia:06d}_g{g}"
            for tag, img in (("a", fa), ("b", fb), ("c", fc)):
                Image.fromarray(img).save(out_dir / f"{base}_{tag}.jpg", quality=92, subsampling=0)
            manifest.write(json.dumps({
                "video": name, "content": content, "split": split, "fps": fps, "gap": g,
                "frames": [f"{name}/{base}_{t}.jpg" for t in "abc"]}) + "\n")
            stats["kept"] += 1
    manifest.close()
    return stats


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--video", type=Path, required=True)
    ap.add_argument("--name", required=True)
    ap.add_argument("--content", required=True, choices=["anime", "animation", "game", "video"])
    ap.add_argument("--out", type=Path, default=Path("data/triplets"))
    ap.add_argument("--width", type=int, default=960)
    ap.add_argument("--gaps", default="1", help="comma-separated frame gaps, e.g. 1,2 for 60 fps sources")
    ap.add_argument("--stride", type=int, default=3, help="consider a triplet every N frames")
    ap.add_argument("--val-fraction", type=float, default=0.08)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--max-frames", type=int, default=0, help="only the first N frames (quick tests)")
    a = ap.parse_args()
    stats = prepare(a.video, a.name, a.content, a.out, a.width, [int(g) for g in a.gaps.split(",")],
                    a.stride, a.val_fraction, a.seed, a.max_frames)
    print(f"{a.name}: {stats}")


if __name__ == "__main__":
    main()
