"""Collect anime fight-scene clips from YouTube for fine-tuning (private training data, not shared).

Only uploads at the original frame rate are useful: 60 fps uploads of anime are themselves frame
generated (interpolated), which is exactly what the model must not learn from. So:
  1. titles mentioning 60fps / interpolation / AMV edits are skipped,
  2. only video formats at <= 30 fps are downloaded (video only, <= 1080p),
  3. each download is checked for held drawings: real anime repeats most drawings for 2-3 frames,
     while interpolated video has almost no repeated frames. Clips below the threshold are deleted.

    uv run python scripts/fetch_youtube_anime.py --out data/youtube_anime --max-clips 40
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

import numpy as np

QUERIES = [
    "anime fight scene 1080p", "anime fight scene full", "best anime fight scenes",
    "jujutsu kaisen fight scene", "demon slayer fight scene", "one piece fight scene",
    "naruto shippuden fight scene", "bleach thousand year blood war fight scene", "mob psycho 100 fight scene",
    "chainsaw man fight scene", "attack on titan fight scene", "my hero academia fight scene",
    "hunter x hunter fight scene", "fate zero fight scene", "dandadan fight scene", "solo leveling fight scene",
]
SKIP = re.compile(r"60\s*fps|120\s*fps|interpolat|\bamv\b|\bedit\b|smooth|twixtor|live action|reaction|asmr|\bmmd\b",
                  re.I)
YTDLP = ["uvx", "yt-dlp"]


def search(query: str, n: int) -> list[dict]:
    out = subprocess.run([*YTDLP, "--flat-playlist", "-j", f"ytsearch{n}:{query}"],
                         capture_output=True, text=True).stdout
    return [json.loads(l) for l in out.splitlines() if l.strip()]


def held_fraction(path: Path, seconds: int = 40) -> tuple[float, float]:
    """Fraction of consecutive frames that repeat the previous one (at 480 px), and the fps."""
    fps_s = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                                     "stream=r_frame_rate", "-of", "csv=p=0", str(path)], text=True).strip()
    num, den = fps_s.split("/")
    fps = float(num) / float(den or 1)
    w, h = 480, 270
    proc = subprocess.Popen(["ffmpeg", "-v", "error", "-ss", "10", "-t", str(seconds), "-i", str(path), "-vf",
                             f"scale={w}:{h}", "-pix_fmt", "gray", "-f", "rawvideo", "-"], stdout=subprocess.PIPE)
    prev, held, n = None, 0, 0
    while True:
        buf = proc.stdout.read(w * h)
        if len(buf) < w * h:
            break
        f = np.frombuffer(buf, np.uint8).astype(np.int16)
        if prev is not None:
            n += 1
            held += np.abs(f - prev).mean() < 0.6
        prev = f
    proc.wait()
    return (held / n if n else 0.0), fps


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, default=Path("data/youtube_anime"))
    ap.add_argument("--max-clips", type=int, default=40)
    ap.add_argument("--per-query", type=int, default=12)
    ap.add_argument("--min-held", type=float, default=0.25, help="min fraction of repeated frames (real anime)")
    a = ap.parse_args()
    a.out.mkdir(parents=True, exist_ok=True)
    log = (a.out / "sources.jsonl").open("a")

    seen = {p.stem for p in a.out.glob("*.mp4")}
    kept = len(seen)
    for q in QUERIES:
        if kept >= a.max_clips:
            break
        for e in search(q, a.per_query):
            if kept >= a.max_clips:
                break
            vid, title, dur = e.get("id"), e.get("title") or "", e.get("duration") or 0
            if not vid or vid in seen:
                continue
            seen.add(vid)
            if SKIP.search(title) or not 30 <= dur <= 900:
                continue
            dest = a.out / f"{vid}.mp4"
            r = subprocess.run([*YTDLP, "-q", "--no-warnings", "-f",
                                "bv*[fps<=30][height<=1080][ext=mp4]/bv*[fps<=30][height<=1080]",
                                "--remux-video", "mp4", "-o", str(dest), f"https://www.youtube.com/watch?v={vid}"],
                               capture_output=True, text=True)
            if r.returncode != 0 or not dest.exists():
                print(f"  skip {vid}: no <=30 fps format ({r.stderr.strip()[-80:]})", flush=True)
                continue
            frac, fps = held_fraction(dest)
            ok = fps <= 31 and frac >= a.min_held
            print(f"  {'keep' if ok else 'drop'} {vid} {fps:.2f} fps, {frac:.0%} held  {title[:70]}", flush=True)
            if not ok:
                dest.unlink()
                continue
            log.write(json.dumps({"id": vid, "title": title, "duration": dur, "fps": fps, "held": frac,
                                  "query": q}) + "\n")
            log.flush()
            kept += 1
    print(f"{kept} clips in {a.out}")


if __name__ == "__main__":
    sys.exit(main())
