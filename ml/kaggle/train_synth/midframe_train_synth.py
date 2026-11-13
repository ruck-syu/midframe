# Midframe: continue the general MidNet with synthetic large-motion / scrolling-text / HUD samples
# (Kaggle T4). Starts from midframe-ckpt/best.pt; resumes from midframe-ckpt-synth if attached.
import shutil, sys
from pathlib import Path

COMMON = next(Path("/kaggle/input").rglob("common.py"), None)
if COMMON is None:
    sys.exit("common.py missing from the code dataset")
sys.path.insert(0, str(COMMON.parent))
from common import WORK, run, setup_code, setup_data

STEPS = 32_000   # same schedule as the Colab run it may resume
HOURS = 5.5
LR = 2e-4
SYNTH = 0.3

setup_code()
data = setup_data()
run_dir = Path("/kaggle/working/run")
run_dir.mkdir(parents=True, exist_ok=True)
inp = Path("/kaggle/input")
prev = [p for p in inp.rglob("last.pt") if "/midframe-ckpt-synth/" in str(p)]
init = []
if prev:
    for name in ("last.pt", "best.pt", "log.jsonl"):
        if (prev[0].parent / name).exists():
            shutil.copy2(prev[0].parent / name, run_dir / name)
    print("resuming from", prev[0], flush=True)
else:
    base = next((p for p in inp.rglob("best.pt") if "/midframe-ckpt/" in str(p)), None)
    if base is None:
        sys.exit("midframe-ckpt/best.pt not attached")
    init = ["--init", str(base)]
    print("starting from", base, flush=True)
run([sys.executable, "-m", "midframe_ml.train", "--data", str(data), "--teacher", str(WORK / "flownet.pkl"),
     "--run", str(run_dir), "--steps", str(STEPS), "--lr", str(LR), "--synth", str(SYNTH), "--batch", "32",
     "--workers", "4", "--hours", str(HOURS), "--eval-every", "2000", "--log-every", "200", *init], cwd=WORK)
