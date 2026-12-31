#!/bin/bash
# Fetch a finished fine-tune, export it for Midframe, and compare it with the general model on the
# held-out part of your clips.
#
#   ml/kaggle/fetch_finetuned.sh <anime|game|video>
#
# Writes Models/MidNet-<content>.mlpackage (Midframe uses it automatically for that content mode)
# only if it improves full-frame PSNR over the general model. Sheets go to ml/runs/compare/ft_<content>/.
set -euo pipefail
KAGGLE_USER="${KAGGLE_USER:?Set KAGGLE_USER to your Kaggle username}"
cd "$(dirname "$0")/.."
CONTENT=${1:?content: anime, game or video}
case "$CONTENT" in anime|game|video) ;; *) echo "content must be anime, game or video" >&2; exit 2 ;; esac
BASELINE="$PWD/../Models/MidNet.mlpackage"
MODEL="$PWD/exports/MidNet-$CONTENT.mlpackage"
[[ -d $BASELINE ]] || { echo "baseline model missing: $BASELINE" >&2; exit 1; }
KG="uvx --from kaggle kaggle"
if command -v kaggle >/dev/null 2>&1; then KG="kaggle"; fi
OUT=runs/ft_$CONTENT; rm -rf "$OUT"; mkdir -p "$OUT"
$KG kernels output "$KAGGLE_USER/midframe-$CONTENT-tune" -p "$OUT" --force >/dev/null
CK=$(find "$OUT" -name best.pt -print -quit); [[ -n $CK ]] || { echo "no best.pt in the notebook output" >&2; exit 1; }
grep val_psnr "$(dirname "$CK")/log.jsonl" | tail -3 || true
uv run python -m midframe_ml.export --checkpoint "$CK" --out "$MODEL" --bench

MF=../.build/release/Midframe; (cd .. && swift build -c release >/dev/null)
CT=$CONTENT; [[ $CT == game ]] && CT=games
score() {
    MIDFRAME_MODEL=$1 "$MF" eval "data/ft_$CONTENT" --split val --limit 300 --content "$CT" "${@:2}" |
        grep -E '^  (group +(n +classic|engine +moving PSNR)|all +([[:digit:]]+|[Cc]lassic|[Nn]eural)[[:space:]])'
}
echo "==> General model on your clips (val)"
G=$(score "$BASELINE"); echo "$G"
echo "==> Fine-tuned model on your clips (val)"
F=$(score "$MODEL" --out "runs/compare/ft_$CONTENT"); echo "$F"
full_psnr() {
    awk '$1 == "all" && $2 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+([.][0-9]+)?$/ {print $4; exit}'
}
g=$(full_psnr <<< "$G")
f=$(full_psnr <<< "$F")
[[ -n $g && -n $f ]] || { echo "could not read full-frame neural PSNR from Midframe eval" >&2; exit 1; }
if awk -v f="$f" -v g="$g" 'BEGIN{exit !(f > g)}'; then
    target="../Models/MidNet-$CONTENT.mlpackage"
    staging=$(mktemp -d "../Models/.MidNet-$CONTENT.XXXXXX")
    if ! cp -R "$MODEL" "$staging/new"; then
        rm -rf "$staging"
        exit 1
    fi
    if [[ -e $target ]] && ! mv "$target" "$staging/previous"; then
        rm -rf "$staging"
        exit 1
    fi
    if ! mv "$staging/new" "$target"; then
        if [[ -e $staging/previous ]]; then mv "$staging/previous" "$target"; fi
        rm -rf "$staging"
        exit 1
    fi
    rm -rf "$staging"
    echo "==> Fine-tuned model is better ($f vs $g dB): installed as Models/MidNet-$CONTENT.mlpackage"
    echo "    rebuild the app (scripts/build-app.sh) to bundle it"
else
    echo "==> Fine-tuned model is not better ($f vs $g dB); not installed"
fi
