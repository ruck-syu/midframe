#!/bin/bash
# Builds training triplets from the open films (run fetch_open_films.sh first).
#   Big Buck Bunny 60 fps: gaps 1 and 2 (60→120 and 30→60-like motion), stands in for games.
#   Sintel 24 fps: cinematic animation.   Tears of Steel 24 fps: live action + VFX.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=${1:-data/triplets}
rm -f "$OUT/manifest.jsonl"; mkdir -p "$OUT"
uv run python -m midframe_ml.prepare --video data/raw/bbb/*.mp4      --name bbb    --content animation --gaps 1,2 --stride 6 --out "$OUT" &
uv run python -m midframe_ml.prepare --video data/raw/sintel_1080p.mkv --name sintel --content animation --gaps 1   --stride 3 --out "$OUT" &
uv run python -m midframe_ml.prepare --video data/raw/tos_720p.mov    --name tos    --content video     --gaps 1   --stride 3 --out "$OUT" &
wait
echo "triplets: $(wc -l < "$OUT/manifest.jsonl") ($(grep -c '"val"' "$OUT/manifest.jsonl") val)"; du -sh "$OUT"
