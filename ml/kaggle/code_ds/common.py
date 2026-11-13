"""Shared setup for the Kaggle (and Colab) notebooks: unpack code and data into /tmp/midframe."""
from __future__ import annotations

import shutil
import subprocess
import sys
import tarfile
from pathlib import Path

WORK = Path("/tmp/midframe")


def run(cmd, **kw):
    print("$", " ".join(map(str, cmd)), flush=True)
    subprocess.run(cmd, check=True, **kw)


def find(root: Path, name: str) -> Path | None:
    hits = sorted(root.rglob(name)) if root.exists() else []
    return hits[0] if hits else None


def setup_code(inputs: Path = Path("/kaggle/input")) -> Path:
    """Unpacks midframe_ml + RIFE weights from the code dataset (archive or auto-extracted)."""
    WORK.mkdir(parents=True, exist_ok=True)
    tgz = find(inputs, "midframe_ml.tar.gz")
    if tgz:
        with tarfile.open(tgz) as t:
            t.extractall(WORK, filter="data")
    else:
        pkg = find(inputs, "student.py")
        if not pkg:
            sys.exit("code dataset not found under " + str(inputs))
        base = pkg.parent.parent
        for item in ("midframe_ml", "scripts", "pyproject.toml", "flownet.pkl"):
            src = base / item
            if src.is_dir():
                shutil.copytree(src, WORK / item, dirs_exist_ok=True)
            elif src.exists():
                shutil.copy2(src, WORK / item)
    if not (WORK / "flownet.pkl").exists():
        sys.exit("teacher weights flownet.pkl missing from the code dataset")
    print("code ready in", WORK, flush=True)
    return WORK


def setup_data(inputs: Path = Path("/kaggle/input")) -> Path:
    """Unpacks the triplet archives produced by the prep notebook into /tmp/midframe/data/triplets."""
    out = WORK / "data" / "triplets"
    out.mkdir(parents=True, exist_ok=True)
    manifest = find(inputs, "manifest.jsonl")
    tars = sorted(inputs.rglob("triplets_*.tar"))
    if not manifest or not tars:
        sys.exit("triplet data not found (attach the midframe-prep notebook output)")
    for t in tars:
        print("unpacking", t.name, flush=True)
        with tarfile.open(t) as tf:
            tf.extractall(out, filter="data")
    shutil.copy2(manifest, out / "manifest.jsonl")
    n = sum(1 for _ in open(out / "manifest.jsonl"))
    print(f"data ready: {n} triplets in {out}", flush=True)
    return out
