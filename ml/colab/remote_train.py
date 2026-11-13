# Starts (or resumes) the synthetic training run in the background on the Colab VM.
import os, subprocess, sys
from pathlib import Path
run = Path("/content/mf/run"); run.mkdir(exist_ok=True)
STEPS = int(os.environ.get("MF_STEPS", "32000")); HOURS = os.environ.get("MF_HOURS", "4.3")
init = [] if (run / "last.pt").exists() else ["--init", "/content/mf/init_best.pt"]
cmd = [sys.executable, "-m", "midframe_ml.train", "--data", "/tmp/midframe/data/triplets",
       "--teacher", "/tmp/midframe/flownet.pkl", "--run", str(run), "--steps", str(STEPS), "--lr", "2e-4",
       "--synth", "0.3", "--batch", "32", "--workers", "4", "--hours", HOURS, "--eval-every", "2000",
       "--log-every", "200", *init]
log = open("/content/mf/train.log", "a")
p = subprocess.Popen(cmd, cwd="/tmp/midframe", stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
open("/content/mf/train.pid", "w").write(str(p.pid))
print("started", p.pid, " ".join(cmd[3:]), flush=True)
