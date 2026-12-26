# Runs on the Colab VM (via `colab exec`): fetch the film triplets from the Kaggle prep notebook,
# unpack code + data, then start training in the background. Re-running is safe.
import os, subprocess, sys, shutil, json
from pathlib import Path
W = Path("/content/mf"); W.mkdir(exist_ok=True)
os.makedirs("/root/.kaggle", exist_ok=True)
for f in ("kaggle.json", "access_token"):
    if (W / f).exists():
        shutil.move(str(W / f), f"/root/.kaggle/{f}"); os.chmod(f"/root/.kaggle/{f}", 0o600)
if not (W / "prep").exists():
    kaggle_user = os.environ["KAGGLE_USER"]
    subprocess.run([sys.executable, "-m", "pip", "-q", "install", "kaggle"], check=True)
    subprocess.run(["kaggle", "kernels", "output", f"{kaggle_user}/midframe-prep", "-p", str(W / "prep")], check=True)
sys.path.insert(0, str(W))
import common
common.WORK = Path("/tmp/midframe")
inputs = W
common.setup_code(inputs)
data = common.setup_data(W / "prep")
print("READY", data, flush=True)
