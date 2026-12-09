# Midframe: fine-tune MidNet for one content type on the user's clips (Kaggle T4).
# Starts from the general model and trains on the clips mixed with the
# original film data (so it doesn't forget), the clips making up about 60% of each batch.
import json, random, shutil, sys
from pathlib import Path

COMMON = next(Path("/kaggle/input").rglob("common.py"), None)
if COMMON is None:
    sys.exit("common.py missing from the code dataset")
sys.path.insert(0, str(COMMON.parent))
from common import WORK, run, setup_code, setup_data

CONTENT = "__CONTENT__"
STEPS = 14_000
HOURS = 2.0   # Kaggle GPU quota is 6 h/week on this account
LR = 1e-4
SYNTH = 0.2      # keep the synthetic large-motion / text / HUD skills

setup_code()
data = setup_data()

# Oversample the clips (their videos are named ft_*) to ~60% of the training rows.
rows = [json.loads(l) for l in open(data / "manifest.jsonl") if l.strip()]
clips = [r for r in rows if r["video"].startswith("ft_") and r["split"] == "train"]
films = [r for r in rows if not r["video"].startswith("ft_") and r["split"] == "train"]
vals = [r for r in rows if r["split"] == "val" and r["video"].startswith("ft_")]   # score on the clips only
if not clips:
    sys.exit("no clip triplets found (attach the midframe-ft-<content> dataset)")
k = max(1, round(1.5 * len(films) / len(clips)))
random.seed(0)
with open(data / "manifest.jsonl", "w") as f:
    for r in clips * k + films + vals:
        f.write(json.dumps(r) + "\n")
print(f"{len(clips)} clip triplets (x{k}), {len(films)} film triplets, {len(vals)} clip val triplets", flush=True)

run_dir = Path("/kaggle/working/run")
run_dir.mkdir(parents=True, exist_ok=True)
prev = [p for p in Path("/kaggle/input").rglob("last.pt") if f"/midframe-ft-{CONTENT}-ckpt/" in str(p)]
if prev:                       # resuming an interrupted fine-tune
    for name in ("last.pt", "best.pt", "log.jsonl"):
        if (prev[0].parent / name).exists():
            shutil.copy2(prev[0].parent / name, run_dir / name)
    init = []
else:
    ckpts = list(Path("/kaggle/input").rglob("best.pt"))
    base = next((p for p in ckpts if "/midframe-ckpt-synth/" in str(p)), None)
    if base is None and CONTENT != "game":
        base = next((p for p in ckpts if "/midframe-ckpt/" in str(p)), None)
    if base is None:
        sys.exit("required general checkpoint missing (game requires midframe-ckpt-synth/best.pt)")
    print("starting from", base, flush=True)
    init = ["--init", str(base)]
game_options = ["--device", "cuda", "--confidence-head"] if CONTENT == "game" else []
run([sys.executable, "-m", "midframe_ml.train", "--data", str(data), "--teacher", str(WORK / "flownet.pkl"),
     "--run", str(run_dir), "--steps", str(STEPS), "--lr", str(LR), "--batch", "32",
     "--workers", "4", "--hours", str(HOURS), "--synth", str(SYNTH), "--eval-every", "1000", "--log-every", "200",
     *init, *game_options], cwd=WORK)
