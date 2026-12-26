#!/bin/bash
# Fetch a finished fine-tune, export it for Midframe, and compare it with the general model on the
# held-out part of your clips.
#
#   ml/kaggle/fetch_finetuned.sh <anime|game|video>
#
# Writes Models/MidNet-<content>.mlpackage (Midframe uses it automatically for that content mode)
# only if it beats the general model; sheets go to ml/runs/compare/ft_<content>/.
set -euo pipefail
KAGGLE_USER="${KAGGLE_USER:?Set KAGGLE_USER to your Kaggle username}"
cd "$(dirname "$0")/.."
CONTENT=${1:?content: anime, game or video}
KG="uvx --from kaggle kaggle"
OUT=runs/ft_$CONTENT; rm -rf "$OUT"; mkdir -p "$OUT"
$KG kernels output "$KAGGLE_USER/midframe-$CONTENT-tune" -p "$OUT" --force >/dev/null
CK=$(find "$OUT" -name best.pt | head -1); [[ -n $CK ]] || { echo "no best.pt in the notebook output" >&2; exit 1; }
grep val_psnr "$(dirname "$CK")/log.jsonl" | tail -3 || true
uv run python -m midframe_ml.export --checkpoint "$CK" --out "exports/MidNet-$CONTENT.mlpackage" | grep -v Warn

MF=../.build/release/Midframe; (cd .. && swift build -c release >/dev/null)
CT=$CONTENT; [[ $CT == game ]] && CT=games
score() {
    MIDFRAME_MODEL=$1 "$MF" eval "data/ft_$CONTENT" --split val --limit 300 --content "$CT" "${@:2}" |
        grep -E '^  all +[[:digit:]]+[[:space:]]'
}
echo "==> General model on your clips (val):";    G=$(score "$PWD/../Models/MidNet.mlpackage"); echo "$G"
echo "==> Fine-tuned model on your clips (val):"; F=$(score "$PWD/exports/MidNet-$CONTENT.mlpackage" --out "runs/compare/ft_$CONTENT"); echo "$F"
g=$(echo "$G" | awk '{print $4}'); f=$(echo "$F" | awk '{print $4}')
if awk -v f="$f" -v g="$g" 'BEGIN{exit !(f > g + 0.1)}'; then
    rm -rf "../Models/MidNet-$CONTENT.mlpackage"; cp -R "exports/MidNet-$CONTENT.mlpackage" ../Models/
    echo "==> Fine-tuned model is better ($f vs $g dB): installed as Models/MidNet-$CONTENT.mlpackage"
    echo "    rebuild the app (scripts/build-app.sh) to bundle it"
else
    echo "==> Fine-tuned model is not better ($f vs $g dB); not installed"
fi
