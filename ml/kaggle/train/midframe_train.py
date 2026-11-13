# Midframe: train MidNet on a Kaggle T4. Resumes from the variant's checkpoint dataset if attached.
# Stops cleanly before the 12 h session cap; /kaggle/working/run/last.pt is the next checkpoint.
import shutil, subprocess, sys
from pathlib import Path

COMMON = next(Path("/kaggle/input").rglob("common.py"), None)
if COMMON is None:
    sys.exit("common.py missing from the code dataset")
sys.path.insert(0, str(COMMON.parent))
from common import WORK, find, run, setup_code, setup_data

VARIANT = "base"    # "base" (2.4 M params, 4.5 ms) or "m" (4.5 M params, 6.1 ms on the Neural Engine)
WIDTHS = {"base": "24,48,96,128,160", "m": "32,64,128,176,224"}[VARIANT]
CKPT = {"base": "midframe-ckpt", "m": "midframe-ckpt-m"}[VARIANT]
STEPS = 150_000     # total steps of the whole run (cosine schedule length); same in every session
HOURS = 7.0        # training time this session (Kaggle sessions end at 12 h)

setup_code()
data = setup_data()
run_dir = Path("/kaggle/working/run")
run_dir.mkdir(parents=True, exist_ok=True)
ckpt_root = Path("/kaggle/input")
prev = [p for p in ckpt_root.rglob("last.pt") if f"/{CKPT}/" in str(p) + "/"]
if prev:
    shutil.copy2(prev[0], run_dir / "last.pt")
    for extra in ("best.pt", "log.jsonl"):
        e = prev[0].parent / extra
        if e.exists():
            shutil.copy2(e, run_dir / extra)
    print("resuming from", prev[0], flush=True)
else:
    print("no checkpoint attached: starting a new run", flush=True)
run(["nvidia-smi", "--query-gpu=name,memory.total", "--format=csv"])
run([sys.executable, "-m", "midframe_ml.train", "--data", str(data), "--teacher", str(WORK / "flownet.pkl"),
     "--run", str(run_dir), "--steps", str(STEPS), "--widths", WIDTHS, "--batch", "32", "--workers", "4",
     "--hours", str(HOURS), "--eval-every", "2000", "--log-every", "200"], cwd=WORK)
