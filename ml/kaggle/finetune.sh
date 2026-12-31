#!/bin/bash
# Fine-tune MidNet on your own clips for one content type, on Kaggle.
#
#   ml/kaggle/finetune.sh <anime|game|video> <folder-with-clips>
#
#  1. prepares training triplets from every video in the folder (locally, with ffmpeg):
#     anime: held drawings collapsed (twos/threes); 50/60 fps games: 1- and 2-frame gaps
#  2. uploads them as the private dataset $KAGGLE_USER/midframe-ft-<content>
#  3. refreshes the code dataset and starts the fine-tune notebook on a Kaggle T4
# Afterwards: ml/kaggle/fetch_finetuned.sh <content>
# DRY_RUN=1 stops after step 1 (check the triplet counts first).
# GAME_STRIDE=16 samples high-frame-rate game footage every 16 frames (default: 4).
# REUSE_PREPARED=1 uploads the triplets from a completed dry run.
# MIDFRAME_ARCH selects v1 or v2 (default: v2 for game, v1 for anime and video).
set -euo pipefail
KAGGLE_USER="${KAGGLE_USER:?Set KAGGLE_USER to your Kaggle username}"
CONTENT=${1:?content: anime, game or video}; SRC=${2:?folder with clips}
case "$CONTENT" in anime|game|video) ;; *) echo "content must be anime, game or video" >&2; exit 2 ;; esac
DEFAULT_ARCH=v1
if [[ $CONTENT == game ]]; then DEFAULT_ARCH=v2; fi
ARCH=${MIDFRAME_ARCH:-$DEFAULT_ARCH}
case "$ARCH" in v1|v2) ;; *) echo "MIDFRAME_ARCH must be v1 or v2" >&2; exit 2 ;; esac
if [[ -d $SRC ]]; then SRC=$(cd "$SRC" && pwd); fi
cd "$(dirname "$0")/.."
KG="uvx --from kaggle kaggle"
if command -v kaggle >/dev/null 2>&1; then KG="kaggle"; fi
DATA=data/ft_$CONTENT
GAME_STRIDE=${GAME_STRIDE:-4}
if [[ $CONTENT == game && ! $GAME_STRIDE =~ ^[1-9][0-9]*$ ]]; then
    echo "GAME_STRIDE must be a positive integer" >&2
    exit 2
fi

if [[ -z ${REUSE_PREPARED:-} ]]; then
    [[ -d $SRC ]] || { echo "clip directory not found: $SRC" >&2; exit 1; }
    rm -rf "$DATA"; mkdir -p "$DATA"
    echo "==> Preparing triplets from $SRC"
    while IFS= read -r -d '' f; do
        name="ft_$(basename "${f%.*}" | sed 's/[^A-Za-z0-9_-]/_/g' | cut -c1-40)"
        fps=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "$f" < /dev/null | awk -F/ '{printf "%d", $1/($2?$2:1)}')
        args=(--video "$f" --name "$name" --content "$CONTENT" --out "$DATA" --val-fraction 0.1)
        if [[ $CONTENT == anime ]]; then args+=(--held --stride 2)
        elif [[ $fps -ge 50 ]]; then
            stride=4
            [[ $CONTENT != game ]] || stride=$GAME_STRIDE
            args+=(--gaps 1,2 --stride "$stride")
        else args+=(--gaps 1 --stride 3); fi
        echo "  $name (${fps} fps)"
        uv run python -m midframe_ml.prepare "${args[@]}" < /dev/null | sed 's/^/    /'
    done < <(find "$SRC" -maxdepth 2 -type f \( -iname '*.mp4' -o -iname '*.mkv' -o -iname '*.mov' -o -iname '*.webm' -o -iname '*.m4v' -o -iname '*.avi' \) -print0)
fi
[[ -s $DATA/manifest.jsonl ]] || { echo "no triplets found in $DATA" >&2; exit 1; }
uv run python - "$DATA/manifest.jsonl" <<'PY'
from collections import Counter
import json
from pathlib import Path
import sys

rows = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines()]
counts = Counter(row["split"] for row in rows)
clips = len({row["video"] for row in rows})
print(f"  {len(rows)} triplets from {clips} clips ({counts['train']} train / {counts['val']} val)")
if not counts["train"] or not counts["val"]:
    sys.exit("both the train and validation splits need triplets")
PY
[[ -n ${DRY_RUN:-} ]] && exit 0

SLUG=midframe-$CONTENT-tune
CHECKPOINTS=""
if [[ $ARCH == v1 ]]; then
    if [[ $CONTENT == game ]]; then
        $KG datasets status "$KAGGLE_USER/midframe-ckpt-synth"
        CHECKPOINTS=", \"$KAGGLE_USER/midframe-ckpt-synth\""
    else
        CHECKPOINTS=", \"$KAGGLE_USER/midframe-ckpt\""
        if $KG datasets status "$KAGGLE_USER/midframe-ckpt-synth" >/dev/null 2>&1; then
            CHECKPOINTS+=", \"$KAGGLE_USER/midframe-ckpt-synth\""
        fi
    fi
fi
if [[ $CONTENT == game ]] && $KG datasets status "$KAGGLE_USER/midframe-ft-game-ckpt" >/dev/null 2>&1; then
    CHECKPOINTS+=", \"$KAGGLE_USER/midframe-ft-game-ckpt\""
fi

echo "==> Uploading dataset midframe-ft-$CONTENT"
DS=kaggle/ft_ds_$CONTENT
rm -rf "$DS"; mkdir -p "$DS"
COPYFILE_DISABLE=1 tar -cf "$DS/triplets_ft_$CONTENT.tar" -C "$DATA" --exclude manifest.jsonl .
cp "$DATA/manifest.jsonl" "$DS/"
echo "{\"title\": \"midframe-ft-$CONTENT\", \"id\": \"$KAGGLE_USER/midframe-ft-$CONTENT\", \"licenses\": [{\"name\": \"other\"}]}" > "$DS/dataset-metadata.json"
if $KG datasets status "$KAGGLE_USER/midframe-ft-$CONTENT" >/dev/null 2>&1; then
    $KG datasets version -p "$DS" -m "clips $(date +%F_%H%M)" -q
else
    $KG datasets create -p "$DS" -q
fi

echo "==> Refreshing the code dataset"
./kaggle/build_code_dataset.sh >/dev/null
CODE_STAGE="$(mktemp -d)"
trap 'rm -rf "$CODE_STAGE"' EXIT
cp kaggle/code_ds/common.py kaggle/code_ds/midframe_ml.tar.gz "$CODE_STAGE/"
sed "s|<KAGGLE_USER>|$KAGGLE_USER|g" kaggle/code_ds/dataset-metadata.json > "$CODE_STAGE/dataset-metadata.json"
$KG datasets version -p "$CODE_STAGE" -m "code $(date +%F_%H%M)" -q

echo "==> Starting the fine-tune notebook ($ARCH)"
K=kaggle/ft_kernel_$CONTENT
rm -rf "$K"; mkdir -p "$K"
sed -e "s/__CONTENT__/$CONTENT/" -e "s/__ARCH__/$ARCH/" kaggle/finetune/midframe_finetune.py > "$K/midframe_ft_$CONTENT.py"
cat > "$K/kernel-metadata.json" <<META
{
  "id": "$KAGGLE_USER/$SLUG", "title": "$SLUG", "code_file": "midframe_ft_$CONTENT.py",
  "language": "python", "kernel_type": "script", "is_private": "true", "enable_gpu": "true",
  "enable_tpu": "false", "enable_internet": "false", "machine_shape": "NvidiaTeslaT4",
  "dataset_sources": ["$KAGGLE_USER/midframe-ml-code", "$KAGGLE_USER/midframe-ft-$CONTENT"$CHECKPOINTS],
  "competition_sources": [], "kernel_sources": ["$KAGGLE_USER/midframe-prep"], "model_sources": []
}
META
echo "    (waiting a minute for the datasets to finish processing)"; sleep 60
$KG kernels push -p "$K"
echo "==> Submitted: https://www.kaggle.com/code/$KAGGLE_USER/$SLUG"
echo "    When it finishes: ml/kaggle/fetch_finetuned.sh $CONTENT"
