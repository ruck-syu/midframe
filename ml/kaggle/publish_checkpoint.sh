#!/bin/bash
# Downloads the latest checkpoint of a variant's Kaggle training notebook and publishes it as a new
# version of its private checkpoint dataset (the hand-off point between sessions).
#   ./publish_checkpoint.sh base   → midframe-train   → <KAGGLE_USER>/midframe-ckpt
#   ./publish_checkpoint.sh m      → midframe-train-m → <KAGGLE_USER>/midframe-ckpt-m
#   ./publish_checkpoint.sh synth  → midframe-train-synth → <KAGGLE_USER>/midframe-ckpt-synth
#   ./publish_checkpoint.sh ft-anime → midframe-ft-anime → <KAGGLE_USER>/midframe-ft-anime-ckpt
set -euo pipefail
KAGGLE_USER="${KAGGLE_USER:?Set KAGGLE_USER to your Kaggle username}"
cd "$(dirname "$0")"
VARIANT=${1:-base}
case "$VARIANT" in
  base) KERNEL=midframe-train;   DS=midframe-ckpt ;;
  m)    KERNEL=midframe-train-m; DS=midframe-ckpt-m ;;
  synth) KERNEL=midframe-train-synth; DS=midframe-ckpt-synth ;;
  ft-*) KERNEL=midframe-${VARIANT#ft-}-tune; DS=midframe-${VARIANT}-ckpt ;;
  *) echo "variant must be base, m, synth or ft-<content>" >&2; exit 2 ;;
esac
D=ckpt_ds_$VARIANT; mkdir -p "$D"; rm -f "$D"/*.pt "$D"/log.jsonl
uvx --from kaggle kaggle kernels output "$KAGGLE_USER/$KERNEL" -p "$D/_out" --force >/dev/null
cp "$D"/_out/run/last.pt "$D"/; cp "$D"/_out/run/log.jsonl "$D"/ 2>/dev/null || true
cp "$D"/_out/run/best.pt "$D"/ 2>/dev/null || true; rm -rf "$D/_out"
cat > "$D/dataset-metadata.json" <<META
{"title": "$DS", "id": "$KAGGLE_USER/$DS", "licenses": [{"name": "other"}]}
META
if uvx --from kaggle kaggle datasets status "$KAGGLE_USER/$DS" >/dev/null 2>&1; then
    uvx --from kaggle kaggle datasets version -p "$D" -m "checkpoint $(date +%F_%H%M)"
else
    uvx --from kaggle kaggle datasets create -p "$D"
fi
ls -la "$D"
