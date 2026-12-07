"""Export MidNet to Core ML and benchmark it on the Mac's compute units.

    python -m midframe_ml.export --checkpoint runs/x/best.pt --width 960 --height 544 --out exports/midnet.mlpackage
    python -m midframe_ml.export --random --bench          # architecture speed check, untrained
"""
from __future__ import annotations

import argparse
import time
from pathlib import Path

import numpy as np
import torch

from .student import MidNet, count_params


class _Wrapped(torch.nn.Module):
    """Core ML-friendly signature with one tensor for flow, mask, and optional confidence."""

    def __init__(self, net: MidNet):
        super().__init__()
        self.net = net

    def forward(self, img0, img1, t):
        flow, mask, conf = self.net(img0, img1, t, return_confidence=True)
        return torch.cat((flow, mask, conf), 1) if conf is not None else torch.cat((flow, mask), 1)


def export(net: MidNet, width: int, height: int, out: Path, images: bool = True):
    """images=True: img0/img1 are 32BGRA pixel buffers (what Midframe feeds it; Core ML converts
    on the way in). images=False: float tensors in [0,1] (for testing from Python)."""
    import coremltools as ct

    net = net.eval().float()
    ex = (torch.rand(1, 3, height, width), torch.rand(1, 3, height, width), torch.full((1, 1, 1, 1), 0.5))
    traced = torch.jit.trace(_Wrapped(net).eval(), ex)
    model = ct.convert(
        traced,
        inputs=[*(ct.ImageType(name=n, shape=ex[0].shape, scale=1 / 255.0, color_layout=ct.colorlayout.RGB)
                  if images else ct.TensorType(name=n, shape=ex[0].shape) for n in ("img0", "img1")),
                ct.TensorType(name="t", shape=ex[2].shape)],
        outputs=[ct.TensorType(name="flow_mask", dtype=np.float16)],
        minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT16,
        convert_to="mlprogram",
    )
    fields = "flows to frame 0/1, blend mask, and confidence" if net.confidence_head else "flows to frame 0/1 and blend mask"
    model.short_description = f"Midframe MidNet: {fields} at 1/4 resolution"
    out.parent.mkdir(parents=True, exist_ok=True)
    model.save(str(out))
    return out


def bench(path: Path, width: int, height: int, runs: int = 30):
    import coremltools as ct
    from PIL import Image

    rnd = lambda: Image.fromarray((np.random.rand(height, width, 3) * 255).astype(np.uint8))
    feeds = {"img0": rnd(), "img1": rnd(), "t": np.full((1, 1, 1, 1), 0.5, np.float32)}
    for name, cu in [("Neural Engine (+CPU)", ct.ComputeUnit.CPU_AND_NE), ("GPU (+CPU)", ct.ComputeUnit.CPU_AND_GPU),
                     ("all", ct.ComputeUnit.ALL)]:
        m = ct.models.MLModel(str(path), compute_units=cu)
        for _ in range(5):
            m.predict(feeds)
        t0 = time.perf_counter()
        for _ in range(runs):
            m.predict(feeds)
        print(f"  {name:22s} {(time.perf_counter() - t0) / runs * 1000:6.2f} ms")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--checkpoint", type=Path)
    ap.add_argument("--random", action="store_true", help="untrained weights (speed check)")
    ap.add_argument("--confidence-head", action="store_true", help="include the confidence channel with --random")
    ap.add_argument("--width", type=int, default=960)
    ap.add_argument("--height", type=int, default=544)
    ap.add_argument("--out", type=Path, default=Path("exports/midnet.mlpackage"))
    ap.add_argument("--bench", action="store_true")
    ap.add_argument("--tensor-inputs", action="store_true", help="float tensor inputs instead of images")
    a = ap.parse_args()
    if a.checkpoint:
        state = torch.load(a.checkpoint, map_location="cpu", weights_only=False)
        weights = state.get("student", state)
        confidence_head = state.get("confidence_head", False) or weights["head.weight"].shape[0] == 6
        net = MidNet(tuple(state.get("widths", (24, 48, 96, 128, 160))), confidence_head=confidence_head)
        net.load_compatible_state_dict(weights)
    elif a.random:
        net = MidNet(confidence_head=a.confidence_head)
    else:
        ap.error("--checkpoint or --random required")
    print(f"MidNet: {count_params(net) / 1e6:.2f} M parameters, input {a.width}x{a.height}")
    export(net, a.width, a.height, a.out, images=not a.tensor_inputs)
    print(f"exported {a.out}")
    if a.bench and not a.tensor_inputs:
        bench(a.out, a.width, a.height)


if __name__ == "__main__":
    main()
