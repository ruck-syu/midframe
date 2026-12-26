#!/bin/bash
# Remaining anime steps after the notebook started: wait, publish, fetch/compare/install.
set -uo pipefail
KAGGLE_USER="${KAGGLE_USER:?Set KAGGLE_USER to your Kaggle username}"
cd "$(dirname "$0")/.."
log() { echo "$(date '+%F %T') $*"; }
while true; do
    st=$(uvx --from kaggle kaggle kernels status "$KAGGLE_USER/midframe-anime-tune" 2>&1 | tail -1)
    case "$st" in
        *COMPLETE*) log "midframe-anime-tune complete"; break ;;
        *ERROR*|*CANCEL*) log "midframe-anime-tune failed: $st"; exit 1 ;;
    esac
    sleep 300
done
./kaggle/publish_checkpoint.sh ft-anime || true
./kaggle/fetch_finetuned.sh anime
log "chain done"
