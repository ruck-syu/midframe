"""Collect short, video-only 1080p60 gameplay segments for MidNet game training.

    uv run --project ml python ml/scripts/fetch_youtube_games.py

The local sources.jsonl records the YouTube IDs, time ranges, and validation results.
Run again with the same output directory to fill missing slots.
"""
from __future__ import annotations

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from fractions import Fraction
import json
from pathlib import Path
import re
import subprocess
import tempfile


GAMES = (
    ("persona-3-reload", "Persona 3 Reload"),
    ("genshin-impact", "Genshin Impact"),
    ("wuthering-waves", "Wuthering Waves"),
    ("elden-ring", "Elden Ring"),
    ("cyberpunk-2077", "Cyberpunk 2077"),
    ("ghost-of-tsushima", "Ghost of Tsushima"),
    ("spider-man-2", "Marvel's Spider-Man 2"),
    ("zenless-zone-zero", "Zenless Zone Zero"),
    ("apex-legends", "Apex Legends"),
    ("doom-eternal", "DOOM Eternal"),
    ("forza-horizon-5", "Forza Horizon 5"),
    ("hades-ii", "Hades II"),
    ("black-myth-wukong", "Black Myth: Wukong"),
    ("lies-of-p", "Lies of P"),
)
SKIP = re.compile(r"interpolat|frame gen|\bDLSS\b|\bAFMF\b|trailer|reaction|benchmark|cutscenes? only", re.I)
YTDLP = ["uvx", "yt-dlp", "--ignore-config", "--no-update", "--no-playlist"]
VIDEO_FORMAT = "bv[height=1080][fps>=50][fps<=61][ext=mp4]/bv[height=1080][fps>=50][fps<=61]"
SECONDS = 65
MAX_REPEAT = 0.10


def search(game: str, limit: int) -> list[dict]:
    query = f"{game} gameplay 60fps no commentary"
    result = subprocess.run([*YTDLP, "--flat-playlist", "-j", f"ytsearch{limit}:{query}"],
                            capture_output=True, text=True, timeout=90)
    if result.returncode and not result.stdout:
        print(f"{game}: search failed: {result.stderr.strip()}", flush=True)
    return [json.loads(line) for line in result.stdout.splitlines() if line.strip()]


def repeat_fraction(path: Path, duration: float) -> float:
    """Check for duplicated frames in three short samples at native cadence."""
    import numpy as np

    repeated, pairs = 0, 0
    for fraction in (0.2, 0.5, 0.8):
        raw = subprocess.check_output([
            "ffmpeg", "-v", "error", "-ss", str(duration * fraction), "-i", str(path),
            "-t", "4", "-vf", "scale=320:180:flags=area,format=gray",
            "-fps_mode", "passthrough", "-enc_time_base", "filter", "-f", "rawvideo", "-",
        ], timeout=60)
        frames = np.frombuffer(raw, dtype=np.uint8).reshape(-1, 320 * 180)
        if len(frames) < 190:
            raise ValueError("too few decoded frames in a cadence sample")
        differences = np.abs(np.diff(frames.astype(np.int16), axis=0)).mean(axis=1)
        repeated += int((differences < 0.6).sum())
        pairs += len(differences)
    return repeated / pairs


def verify(path: Path, max_repeat: float = MAX_REPEAT) -> dict:
    result = subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0",
        "-show_entries", "stream=width,height,avg_frame_rate,duration:format=duration",
        "-of", "json", str(path),
    ], timeout=30)
    media = json.loads(result)
    video = media["streams"][0]
    fps = float(Fraction(video["avg_frame_rate"]))
    duration = float(video.get("duration") or media["format"]["duration"])
    if video["height"] != 1080 or video["width"] != 1920 or not 50 <= fps <= 61:
        raise ValueError(f"{video['width']}x{video['height']} at {fps:.3f} fps")
    if not SECONDS - 1 <= duration <= SECONDS + 6:
        raise ValueError(f"expected a {SECONDS} s section, got {duration:.2f} s")
    repeated = repeat_fraction(path, duration)
    if repeated > max_repeat:
        raise ValueError(f"{repeated:.1%} repeated frames in cadence samples")
    return {"fps": round(fps, 5), "duration": round(duration, 3),
            "repeat_fraction": round(repeated, 4)}


def download(out: Path, slug: str, game: str, entry: dict, max_repeat: float = MAX_REPEAT) -> dict | None:
    video_id, title = entry["id"], entry["title"]
    duration = int(entry["duration"])
    start = min(90, max(25, duration // 4), duration - SECONDS - 5)
    end = start + SECONDS
    url = f"https://www.youtube.com/watch?v={video_id}"
    name = f"{slug}__{video_id}.mp4"
    try:
        with tempfile.TemporaryDirectory(prefix=".download-", dir=out) as tmp:
            clip = Path(tmp) / "clip.mp4"
            result = subprocess.run([
                *YTDLP, "--quiet", "-f", VIDEO_FORMAT, "--download-sections", f"*{start}-{end}",
                "--remux-video", "mp4", "-o", str(clip), url,
            ], capture_output=True, text=True, timeout=180)
            if result.returncode:
                print(f"skip {game} {video_id}: {result.stderr.strip()[-400:]}", flush=True)
                return None
            metadata = verify(clip, max_repeat)
            clip.replace(out / name)
    except (subprocess.SubprocessError, ValueError, KeyError, IndexError, ZeroDivisionError) as error:
        print(f"skip {game} {video_id}: {error}", flush=True)
        return None
    print(f"keep {game} | {video_id} | {metadata['fps']:.3f} fps | {metadata['duration']:.2f} s | {title}",
          flush=True)
    return {"game": game, "id": video_id, "url": url, "title": title, "file": name,
            "section": [start, end], **metadata}


def collect(out: Path, slug: str, game: str, entries: list[dict], seen: set[str],
            max_repeat: float = MAX_REPEAT) -> dict | None:
    for entry in entries:
        video_id = entry["id"]
        if video_id in seen:
            continue
        seen.add(video_id)
        row = download(out, slug, game, entry, max_repeat)
        if row:
            return row
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=Path(__file__).resolve().parents[1] / "data/raw_games")
    parser.add_argument("--max-clips", type=int, default=16)
    parser.add_argument("--per-query", type=int, default=15)
    parser.add_argument("--max-repeat", type=float, default=MAX_REPEAT,
                        help="maximum fraction of repeated frames allowed (default: %(default)s)")
    args = parser.parse_args()
    if not 1 <= args.max_clips <= 2 * len(GAMES) or args.per_query < 1:
        parser.error(f"max-clips must be 1–{2 * len(GAMES)} and per-query must be positive")
    if not 0 <= args.max_repeat <= 1:
        parser.error("max-repeat must be in [0, 1]")
    args.out.mkdir(parents=True, exist_ok=True)
    manifest = args.out / "sources.jsonl"
    existing = [json.loads(line) for line in manifest.read_text().splitlines() if line] if manifest.exists() else []
    existing = {row["id"]: row for row in existing if (args.out / row["file"]).is_file()}
    seen = set(existing)
    accepted = [row for row in existing.values() if row["repeat_fraction"] <= args.max_repeat]
    counts = Counter(row["game"] for row in accepted)
    kept = len(accepted)
    if kept < len(existing):
        print(f"{len(existing) - kept} existing clips exceed --max-repeat and are excluded from the count", flush=True)
    if kept >= args.max_clips:
        print(f"{kept} verified clips from {len(counts)} games in {args.out}", flush=True)
        return 0

    with ThreadPoolExecutor(max_workers=4) as pool, manifest.open("a") as log:
        searches = {game: pool.submit(search, game, args.per_query) for _, game in GAMES}
        candidates = {}
        for game, future in searches.items():
            try:
                entries = future.result()
            except subprocess.TimeoutExpired:
                print(f"{game}: search timed out", flush=True)
                continue
            # Search results can include unrelated clips. Assign each ID to its first game.
            candidates[game] = []
            for entry in entries:
                video_id = entry.get("id") or ""
                if (video_id in seen or not re.fullmatch(r"[\w-]{11}", video_id)
                        or (entry.get("duration") or 0) < 105 or not entry.get("title")
                        or SKIP.search(entry["title"])):
                    continue
                seen.add(video_id)
                candidates[game].append(entry)
            candidates[game].sort(key=lambda entry: (
                entry["duration"] > 1800, "no commentary" not in entry["title"].lower()
            ))
        attempted = {game: set() for game in candidates}

        # Fill one slot per game before collecting a second clip from any game.
        for slots in (1, 2):
            remaining = [(slug, game) for slug, game in GAMES if game in candidates and counts[game] < slots]
            while remaining and kept < args.max_clips:
                batch_size = args.max_clips - kept
                batch, remaining = remaining[:batch_size], remaining[batch_size:]
                downloads = [
                    pool.submit(collect, args.out, slug, game, candidates[game], attempted[game], args.max_repeat)
                    for slug, game in batch
                ]
                for future in as_completed(downloads):
                    row = future.result()
                    if row is None:
                        continue
                    log.write(json.dumps(row) + "\n")
                    log.flush()
                    kept += 1
                    counts[row["game"]] += 1
    print(f"{kept} verified clips from {len(counts)} games in {args.out}", flush=True)
    return int(kept < args.max_clips)


if __name__ == "__main__":
    raise SystemExit(main())
