#!/bin/bash
# Downloads the openly licensed (CC-BY 3.0, Blender Foundation) films used as base training data.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p data/raw/bbb
get() {   # url, destination: skip if already downloaded; never leave a partial file behind
    if [[ ! -s "$2" ]]; then curl -fsSL -o "$2.part" "$1"; mv -f "$2.part" "$2"; fi
}
get https://download.blender.org/demo/movies/BBB/bbb_sunflower_1080p_60fps_normal.mp4.zip data/raw/bbb60.mp4.zip
get https://download.blender.org/demo/movies/Sintel.2010.1080p.mkv data/raw/sintel_1080p.mkv
get https://download.blender.org/demo/movies/ToS/tears_of_steel_720p.mov data/raw/tos_720p.mov
[[ -n "$(ls data/raw/bbb/*.mp4 2>/dev/null)" ]] || unzip -q -o data/raw/bbb60.mp4.zip -d data/raw/bbb
ls -la data/raw data/raw/bbb
