#!/bin/bash
# Babysits the synthetic training run on Colab (session "synth"): checks it every 10 min (which also
# keeps the session active) and pulls the checkpoints every 30 min to ml/runs/colab_synth/.
# Writes runs/colab_synth/STATUS = done | lost when it ends, then stops the session.
set -uo pipefail
cd "$(dirname "$0")/.."
OUT=runs/colab_synth; mkdir -p "$OUT"
T=$(mktemp -d)
cat > "$T/check.py" <<'PY'
import os, json
pid = int(open("/content/mf/train.pid").read())
alive = os.path.exists(f"/proc/{pid}") and "zombie" not in open(f"/proc/{pid}/status").read().lower()
log = open("/content/mf/train.log").read()
last = [l for l in log.splitlines() if l.startswith('{"step"')][-1:] or [""]
print("STATE", "running" if alive else "finished", last[0][:160])
PY
log() { echo "$(date '+%F %T') $*"; }
pull() {
    for f in last.pt best.pt log.jsonl; do
        colab download -s synth "/content/mf/run/$f" "$OUT/$f.tmp" >/dev/null 2>&1 && mv "$OUT/$f.tmp" "$OUT/$f"
    done
    log "pulled checkpoints ($(ls -la "$OUT"/last.pt 2>/dev/null | awk '{print $5}') bytes)"
}
fails=0; n=0
while true; do
    out=$(colab exec -s synth -f "$T/check.py" --timeout 60 2>&1 | grep STATE)
    if [[ -z $out ]]; then
        fails=$((fails + 1)); log "check failed ($fails)"
        if [[ $fails -ge 3 ]]; then echo lost > "$OUT/STATUS"; log "session lost"; exit 0; fi
    else
        fails=0; log "$out"
        n=$((n + 1)); [[ $((n % 3)) -eq 0 ]] && pull
        if [[ $out == *finished* ]]; then
            pull; colab download -s synth /content/mf/train.log "$OUT/train.log" >/dev/null 2>&1
            colab stop -s synth >/dev/null 2>&1
            echo done > "$OUT/STATUS"; log "finished; session stopped"; exit 0
        fi
    fi
    sleep 600
done
