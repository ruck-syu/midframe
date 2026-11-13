#!/bin/bash
# Packs the training code + RIFE teacher weights into kaggle/code_ds/midframe_ml.tar.gz.
set -euo pipefail
cd "$(dirname "$0")/.."
COPYFILE_DISABLE=1 tar -czf kaggle/code_ds/midframe_ml.tar.gz --exclude __pycache__ midframe_ml scripts pyproject.toml \
    -C third_party/rife425 flownet.pkl
tar -tzf kaggle/code_ds/midframe_ml.tar.gz | sed 's/^/  /'
ls -la kaggle/code_ds
