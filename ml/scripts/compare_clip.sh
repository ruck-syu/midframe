#!/bin/bash
# Compare Midframe's engines (classic vs neural) on any video, against its real frames.
#
#   scripts/compare_clip.sh <video> <anime|game|video|animation> [start-seconds] [duration-seconds]
#
# Every other real frame is hidden and regenerated from its neighbours; the script prints the
# scores and writes side-by-side sheets (A | real middle | classic | neural) to runs/compare/<name>/.
# For 50/60 fps sources the 2-frame gap (≈ 30 → 60 fps) is scored too.
set -euo pipefail
cd "$(dirname "$0")/.."
VIDEO=$1; CONTENT=${2:-video}; START=${3:-0}; DUR=${4:-60}
NAME=$(basename "${VIDEO%.*}" | sed 's/[^A-Za-z0-9_-]/_/g')
OUT=runs/compare/$NAME
rm -rf "$OUT"; mkdir -p "$OUT"
FPS=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "$VIDEO" | awk -F/ '{printf "%d", $1/($2?$2:1)}')
GAPS=1; [[ $FPS -ge 50 ]] && GAPS=1,2
echo "==> $NAME: ${FPS} fps, ${DUR}s from ${START}s, gaps $GAPS"
uv run python -m midframe_ml.prepare --video "$VIDEO" --name "$NAME" --content "$CONTENT" --out "$OUT/triplets" \
    --gaps $GAPS --stride 4 --val-fraction 1.0 --start "$START" --duration "$DUR"
MIDFRAME=${MIDFRAME:-../.build/release/Midframe}
[[ -x $MIDFRAME ]] || (cd .. && swift build -c release)
CT=$CONTENT; [[ $CT == game ]] && CT=games; [[ $CT == animation ]] && CT=video
"$MIDFRAME" eval "$OUT/triplets" --split val --limit 300 --content "$CT" --out "$OUT/sheets"
