#!/bin/bash
# One-shot setup + training on a Linux NVIDIA GPU machine (Lambda, RunPod, ...).
#   git clone <repo> && cd <repo>/ml && ./scripts/cloud_bootstrap.sh [extra train args]
set -euo pipefail
cd "$(dirname "$0")/.."
command -v uv >/dev/null || { curl -LsSf https://astral.sh/uv/install.sh | sh; export PATH="$HOME/.local/bin:$PATH"; }
command -v ffmpeg >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq ffmpeg unzip; }
uv sync
uv run python -c "import torch; assert torch.cuda.is_available(), 'no CUDA GPU'; print('GPU:', torch.cuda.get_device_name(0))"
./scripts/setup_teacher.sh
./scripts/fetch_open_films.sh
[[ -s data/triplets/manifest.jsonl ]] || ./scripts/prepare_open_films.sh
mkdir -p runs
uv run python -m midframe_ml.train --data data/triplets --run runs/v1 --workers "$(nproc)" "$@" 2>&1 | tee runs/v1.log
