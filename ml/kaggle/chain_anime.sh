#!/bin/bash
# Step 3 of chain.sh on its own: anime fine-tune on data/youtube_anime, then fetch/compare/install.
set -uo pipefail
KAGGLE_USER="${KAGGLE_USER:?Set KAGGLE_USER to your Kaggle username}"
cd "$(dirname "$0")/.."
KG="uvx --from kaggle kaggle"
log() { echo "$(date '+%F %T') $*"; }
wait_kernel() {
    while true; do
        st=$($KG kernels status "$KAGGLE_USER/$1" 2>&1 | tail -1)
        case "$st" in
            *COMPLETE*) log "$1 complete"; return 0 ;;
            *ERROR*|*CANCEL*) log "$1 failed: $st"; return 1 ;;
        esac
        sleep 300
    done
}
log "anime step start"
./kaggle/finetune.sh anime data/youtube_anime || { log "finetune.sh failed"; exit 1; }
sleep 600
wait_kernel midframe-ft-anime || exit 1
./kaggle/publish_checkpoint.sh ft-anime || true
./kaggle/fetch_finetuned.sh anime
log "chain done"
