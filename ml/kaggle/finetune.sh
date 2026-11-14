#!/bin/bash
# Fine-tune MidNet on your own clips for one content type, on Kaggle.
#
#   ml/kaggle/finetune.sh <anime|game|video> <folder-with-clips>
#
#  1. prepares training triplets from every video in the folder (locally, with ffmpeg):
#     anime: held drawings collapsed (twos/threes); 50/60 fps games: 1- and 2-frame gaps
#  2. uploads them as the private dataset dedruck/midframe-ft-<content>
#  3. refreshes the code dataset and starts the Kaggle notebook midframe-ft-<content> (~4 h on a T4)
# Afterwards: ml/kaggle/fetch_finetuned.sh <content>
# DRY_RUN=1 stops after step 1 (check the triplet counts first).
set -euo pipefail
cd "$(dirname "$0")/.."
CONTENT=${1:?content: anime, game or video}; SRC=${2:?folder with clips}
case "$CONTENT" in anime|game|video) ;; *) echo "content must be anime, game or video" >&2; exit 2 ;; esac
KG="uvx --from kaggle kaggle"
DATA=data/ft_$CONTENT
rm -rf "$DATA"; mkdir -p "$DATA"

echo "==> Preparing triplets from $SRC"
n=0
while IFS= read -r -d '' f; do
    name="ft_$(basename "${f%.*}" | sed 's/[^A-Za-z0-9_-]/_/g' | cut -c1-40)"
    fps=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "$f" < /dev/null | awk -F/ '{printf "%d", $1/($2?$2:1)}')
    args=(--video "$f" --name "$name" --content "$CONTENT" --out "$DATA" --val-fraction 0.1)
    if [[ $CONTENT == anime ]]; then args+=(--held --stride 2)
    elif [[ $fps -ge 50 ]]; then args+=(--gaps 1,2 --stride 4)
    else args+=(--gaps 1 --stride 3); fi
    echo "  $name (${fps} fps)"
    uv run python -m midframe_ml.prepare "${args[@]}" < /dev/null | sed 's/^/    /'
    n=$((n + 1))
done < <(find "$SRC" -maxdepth 2 -type f \( -iname '*.mp4' -o -iname '*.mkv' -o -iname '*.mov' -o -iname '*.webm' -o -iname '*.m4v' -o -iname '*.avi' \) -print0)
[[ $n -gt 0 ]] || { echo "no videos found in $SRC" >&2; exit 1; }
echo "  $(wc -l < "$DATA/manifest.jsonl") triplets from $n clips"
[[ -n ${DRY_RUN:-} ]] && exit 0

echo "==> Uploading dataset midframe-ft-$CONTENT"
DS=kaggle/ft_ds_$CONTENT
rm -rf "$DS"; mkdir -p "$DS"
COPYFILE_DISABLE=1 tar -cf "$DS/triplets_ft_$CONTENT.tar" -C "$DATA" --exclude manifest.jsonl .
cp "$DATA/manifest.jsonl" "$DS/"
echo "{\"title\": \"midframe-ft-$CONTENT\", \"id\": \"dedruck/midframe-ft-$CONTENT\", \"licenses\": [{\"name\": \"other\"}]}" > "$DS/dataset-metadata.json"
if $KG datasets status dedruck/midframe-ft-$CONTENT >/dev/null 2>&1; then
    $KG datasets version -p "$DS" -m "clips $(date +%F_%H%M)" -q
else
    $KG datasets create -p "$DS" -q
fi

echo "==> Refreshing the code dataset"
./kaggle/build_code_dataset.sh >/dev/null
$KG datasets version -p kaggle/code_ds -m "code $(date +%F_%H%M)" -q

echo "==> Starting the fine-tune notebook"
# Start from the synthetic-trained general model when it exists.
SYNTH_DS=""
$KG datasets status dedruck/midframe-ckpt-synth >/dev/null 2>&1 && SYNTH_DS=', "dedruck/midframe-ckpt-synth"'
K=kaggle/ft_kernel_$CONTENT
rm -rf "$K"; mkdir -p "$K"
sed "s/__CONTENT__/$CONTENT/" kaggle/finetune/midframe_finetune.py > "$K/midframe_ft_$CONTENT.py"
cat > "$K/kernel-metadata.json" <<META
{
  "id": "dedruck/midframe-$CONTENT-tune", "title": "midframe-$CONTENT-tune", "code_file": "midframe_ft_$CONTENT.py",
  "language": "python", "kernel_type": "script", "is_private": "true", "enable_gpu": "true",
  "enable_tpu": "false", "enable_internet": "false", "machine_shape": "NvidiaTeslaT4",
  "dataset_sources": ["dedruck/midframe-ml-code", "dedruck/midframe-ckpt", "dedruck/midframe-ft-$CONTENT"$SYNTH_DS],
  "competition_sources": [], "kernel_sources": ["dedruck/midframe-prep"], "model_sources": []
}
META
echo "    (waiting a minute for the datasets to finish processing)"; sleep 60
$KG kernels push -p "$K"
echo "==> Running: https://www.kaggle.com/code/dedruck/midframe-$CONTENT-tune"
echo "    When it finishes (~4 h): ml/kaggle/fetch_finetuned.sh $CONTENT"
