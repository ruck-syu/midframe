#!/bin/bash
# Downloads RIFE 4.25 weights (Practical-RIFE, MIT) for use as the distillation teacher.
set -euo pipefail
cd "$(dirname "$0")/.."
DEST=third_party/rife425
if [[ -f "$DEST/flownet.pkl" ]]; then echo "teacher weights present: $DEST/flownet.pkl"; exit 0; fi
mkdir -p "$DEST" third_party/rife425-dl
uvx gdown "https://drive.google.com/uc?id=1ZKjcbmt1hypiFprJPIKW0Tt0lr_2i7bg" -O third_party/rife425-dl/rife425.zip
unzip -q -o -j third_party/rife425-dl/rife425.zip "train_log/flownet.pkl" -d "$DEST"
echo "teacher weights: $DEST/flownet.pkl"
