# Midframe: build training triplets from the open Blender films (CPU only, no GPU quota).
# Output: /kaggle/working/triplets_<film>.tar + manifest.jsonl  → attach to the training notebook.
import subprocess, sys, tarfile, time
from pathlib import Path

sys.path.insert(0, "/kaggle/input")
COMMON = next(Path("/kaggle/input").rglob("common.py"), None)
if COMMON is None:
    sys.exit("common.py missing from the code dataset")
sys.path.insert(0, str(COMMON.parent))
from common import WORK, run, setup_code

t0 = time.time()
setup_code()
run(["ffmpeg", "-version"], stdout=subprocess.DEVNULL)
raw = WORK / "data" / "raw"
raw.mkdir(parents=True, exist_ok=True)
films = {
    "bbb": "https://download.blender.org/demo/movies/BBB/bbb_sunflower_1080p_60fps_normal.mp4.zip",
    "sintel": "https://download.blender.org/demo/movies/Sintel.2010.1080p.mkv",
    "tos": "https://download.blender.org/demo/movies/ToS/tears_of_steel_720p.mov",
}
for name, url in films.items():
    dest = raw / Path(url).name
    if not dest.exists():
        run(["curl", "-fsSL", "-o", str(dest), url])
run(["unzip", "-q", "-o", str(raw / "bbb_sunflower_1080p_60fps_normal.mp4.zip"), "-d", str(raw)])

out = WORK / "data" / "triplets"
jobs = [
    ("bbb", raw / "bbb_sunflower_1080p_60fps_normal.mp4", "animation", "1,2", "6"),
    ("sintel", raw / "Sintel.2010.1080p.mkv", "animation", "1", "3"),
    ("tos", raw / "tears_of_steel_720p.mov", "video", "1", "3"),
]
procs = [subprocess.Popen([sys.executable, "-m", "midframe_ml.prepare", "--video", str(v), "--name", n,
                           "--content", c, "--gaps", g, "--stride", s, "--out", str(out)], cwd=WORK)
         for n, v, c, g, s in jobs]
if any(p.wait() for p in procs):
    sys.exit("a prepare job failed")

work = Path("/kaggle/working")
for n, *_ in jobs:
    with tarfile.open(work / f"triplets_{n}.tar", "w") as t:   # JPEGs: no point compressing again
        t.add(out / n, arcname=n)
(work / "manifest.jsonl").write_bytes((out / "manifest.jsonl").read_bytes())
rows = (out / "manifest.jsonl").read_text().splitlines()
n_val = sum('"split": "val"' in r for r in rows)
print(f"{len(rows)} triplets ({n_val} val) in {(time.time() - t0) / 60:.1f} min")
run(["ls", "-la", str(work)])
