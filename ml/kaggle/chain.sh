#!/bin/bash
# Runs the remaining training unattended, one Kaggle session after another:
#   1. wait for midframe-train (base, to 150k)      → publish midframe-ckpt
#   2. synthetic run on Colab (watch_synth.sh), or Kaggle midframe-train-synth if Colab dropped it → publish midframe-ckpt-synth
#      → export, score on held-out film frames + self-test; install as Models/MidNet if not worse
#   3. anime fine-tune on data/youtube_anime (~4 h) → fetch_finetuned.sh anime (installs if better)
# Log: ml/runs/chain.log. Start with:  caffeinate -is nohup ml/kaggle/chain.sh >> ml/runs/chain.log 2>&1 &
set -uo pipefail
KAGGLE_USER="${KAGGLE_USER:?Set KAGGLE_USER to your Kaggle username}"
cd "$(dirname "$0")/.."
KG="uvx --from kaggle kaggle"
ROOT=$(cd .. && pwd)
log() { echo "$(date '+%F %T') $*"; }

wait_kernel() {   # $1 = kernel slug; 0 = complete
    while true; do
        st=$($KG kernels status "$KAGGLE_USER/$1" 2>&1 | tail -1)
        case "$st" in
            *COMPLETE*) log "$1 complete"; return 0 ;;
            *ERROR*|*CANCEL*) log "$1 failed: $st"; $KG kernels logs "$KAGGLE_USER/$1" 2>/dev/null | tail -20; return 1 ;;
        esac
        sleep 300
    done
}

push() {          # $1 = kernel dir; retries hourly (e.g. GPU quota not yet reset)
    for _ in $(seq 1 12); do
        out=$($KG kernels push -p "$1" 2>&1); log "$out"
        if echo "$out" | grep -qi "successfully pushed"; then
            sleep 600
            st=$($KG kernels status "$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))[\"id\"])" "$1/kernel-metadata.json")" 2>&1 | tail -1)
            echo "$st" | grep -qiE "ERROR|CANCEL" || return 0
            log "started but failed ($st); retrying in an hour"
        fi
        sleep 3600
    done
    return 1
}

score_heldout() { MIDFRAME_MODEL=$1 "$ROOT/.build/release/Midframe" eval runs/heldout --limit 300 | awk '/^  all/ {print $4}'; }

log "chain start"
(cd "$ROOT" && swift build -c release >/dev/null 2>&1)

# 1
wait_kernel midframe-train || exit 1
./kaggle/publish_checkpoint.sh base && sleep 180

# 2: the synthetic run trains on Colab (ml/colab/watch_synth.sh pulls its checkpoints); publish it.
#    If Colab dropped the session early, Kaggle resumes the same run from the last pulled checkpoint.
publish_dir() {   # $1 = dir with last.pt/best.pt/log.jsonl, $2 = dataset slug
    echo "{\"title\": \"$2\", \"id\": \"$KAGGLE_USER/$2\", \"licenses\": [{\"name\": \"other\"}]}" > "$1/dataset-metadata.json"
    if $KG datasets status "$KAGGLE_USER/$2" >/dev/null 2>&1; then $KG datasets version -p "$1" -m "checkpoint $(date +%F_%H%M)" -q
    else $KG datasets create -p "$1" -q; fi
}
while [[ ! -f runs/colab_synth/STATUS ]]; do sleep 300; done
log "colab synthetic run: $(cat runs/colab_synth/STATUS)"
D=kaggle/ckpt_ds_synth; rm -rf "$D"; mkdir -p "$D"
cp runs/colab_synth/last.pt runs/colab_synth/best.pt runs/colab_synth/log.jsonl "$D/" 2>/dev/null
if [[ $(cat runs/colab_synth/STATUS) == lost ]] && ! grep -q '"step": 32000' runs/colab_synth/log.jsonl 2>/dev/null; then
    [[ -f $D/last.pt ]] && publish_dir "$D" midframe-ckpt-synth && sleep 180
    sed -i '' "s#\"<KAGGLE_USER>/midframe-ckpt\"\\]#\"$KAGGLE_USER/midframe-ckpt\", \"$KAGGLE_USER/midframe-ckpt-synth\"]#; s#<KAGGLE_USER>#$KAGGLE_USER#g" kaggle/train_synth/kernel-metadata.json
    push kaggle/train_synth || { log "could not start midframe-train-synth"; exit 1; }
    wait_kernel midframe-train-synth || exit 1
    ./kaggle/publish_checkpoint.sh synth && sleep 180
else
    publish_dir "$D" midframe-ckpt-synth && sleep 180
fi
grep -E '"val_psnr"' kaggle/ckpt_ds_synth/log.jsonl | tail -3
uv run python -m midframe_ml.export --checkpoint kaggle/ckpt_ds_synth/best.pt --out exports/MidNet-synth.mlpackage 2>&1 | grep exported
old=$(score_heldout "$ROOT/Models/MidNet.mlpackage"); new=$(score_heldout "$PWD/exports/MidNet-synth.mlpackage")
log "held-out films, neural engine: current $old dB, synthetic-trained $new dB"
MIDFRAME_MODEL=$PWD/exports/MidNet-synth.mlpackage "$ROOT/.build/release/Midframe" selftest 2>&1 | sed -n '/neural engine vs/,/neural warp/p'
if awk -v n="$new" -v o="$old" 'BEGIN{exit !(n >= o - 0.1)}'; then
    rm -rf "$ROOT/Models/MidNet.mlpackage.prev"; mv "$ROOT/Models/MidNet.mlpackage" "$ROOT/Models/MidNet.mlpackage.prev"
    cp -R exports/MidNet-synth.mlpackage "$ROOT/Models/MidNet.mlpackage"
    log "installed the synthetic-trained model as Models/MidNet.mlpackage (previous kept as .prev)"
else
    log "synthetic-trained model is worse on real footage; not installed"
fi

# 3
if ls data/youtube_anime/*.mp4 >/dev/null 2>&1; then
    ./kaggle/finetune.sh anime data/youtube_anime || exit 1
    wait_kernel midframe-ft-anime || exit 1
    ./kaggle/publish_checkpoint.sh ft-anime || true
    ./kaggle/fetch_finetuned.sh anime
fi
log "chain done"
