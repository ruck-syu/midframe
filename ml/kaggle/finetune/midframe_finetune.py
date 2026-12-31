# Midframe: train MidNet for one content type on clips mixed with the original film data (Kaggle T4).
import json
import shutil
import sys
from pathlib import Path

COMMON = next(Path("/kaggle/input").rglob("common.py"), None)
if COMMON is None:
    sys.exit("common.py missing from the code dataset")
sys.path.insert(0, str(COMMON.parent))
from common import WORK, run, setup_code, setup_data

CONTENT = "__CONTENT__"
ARCH = "__ARCH__"
if ARCH.startswith("__"):
    ARCH = "v2" if CONTENT == "game" else "v1"
STEPS = 30_000 if ARCH == "v2" else 14_000
HOURS = 8.0 if ARCH == "v2" else 2.0   # stays well under Kaggle's 12 h session cap
LR = 4e-4 if ARCH == "v2" else 1e-4
SYNTH = 0.2      # keep the synthetic large-motion / text / HUD skills

setup_code()
data = setup_data()

# Oversample the clips (named ft_*) to ~80% of game rows and ~60% of other rows.
rows = [json.loads(l) for l in open(data / "manifest.jsonl") if l.strip()]
clips = [r for r in rows if r["video"].startswith("ft_") and r["split"] == "train"]
films = [r for r in rows if not r["video"].startswith("ft_") and r["split"] == "train"]
vals = [r for r in rows if r["split"] == "val" and r["video"].startswith("ft_")]   # score on the clips only
if not clips:
    sys.exit("no clip triplets found (attach the midframe-ft-<content> dataset)")
clip_to_film_ratio = 4.0 if CONTENT == "game" else 1.5
k = max(1, round(clip_to_film_ratio * len(films) / len(clips)))
with open(data / "manifest.jsonl", "w") as f:
    for r in clips * k + films + vals:
        f.write(json.dumps(r) + "\n")
print(f"{len(clips)} clip triplets (x{k}), {len(films)} film triplets, {len(vals)} clip val triplets", flush=True)

run_dir = Path("/kaggle/working/run")
run_dir.mkdir(parents=True, exist_ok=True)
prev = next((p for p in Path("/kaggle/input").rglob("last.pt") if f"midframe-ft-{CONTENT}-ckpt" in p.parts), None)
if prev is not None:
    import torch

    checkpoint_arch = torch.load(prev, map_location="meta", weights_only=True).get("arch", "v1")
    if checkpoint_arch != ARCH:
        print(f"skipping {checkpoint_arch} checkpoint for {ARCH}: {prev}", flush=True)
        prev = None

init = []
if prev is not None:
    for name in ("last.pt", "best.pt", "log.jsonl"):
        if (prev.parent / name).exists():
            shutil.copy2(prev.parent / name, run_dir / name)
elif ARCH == "v1":
    ckpts = list(Path("/kaggle/input").rglob("best.pt"))
    base = next((p for p in ckpts if "/midframe-ckpt-synth/" in str(p)), None)
    if base is None and CONTENT != "game":
        base = next((p for p in ckpts if "/midframe-ckpt/" in str(p)), None)
    if base is None:
        required = "midframe-ckpt-synth" if CONTENT == "game" else "midframe-ckpt-synth or midframe-ckpt"
        sys.exit(f"required general checkpoint missing: {required}")
    print("starting from", base, flush=True)
    init = ["--init", str(base)]
game_options = []
batch = "32"
if CONTENT == "game":
    batch = "16"
    game_options = ["--device", "cuda", "--midpoint-only", "--teacher-weight", "0", "--game-losses",
                    "--confidence-head", "--crop-w", "512", "--crop-h", "288", "--random-scale-crop",
                    "--grad-accum", "2"]
run([sys.executable, "-m", "midframe_ml.train", "--data", str(data), "--teacher", str(WORK / "flownet.pkl"),
     "--run", str(run_dir), "--arch", ARCH, "--steps", str(STEPS), "--lr", str(LR), "--batch", batch,
     "--workers", "4", "--hours", str(HOURS), "--synth", str(SYNTH), "--eval-every", "1000", "--log-every", "200",
     *init, *game_options], cwd=WORK)
