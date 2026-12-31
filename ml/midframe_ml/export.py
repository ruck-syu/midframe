"""Export MidNet to Core ML and benchmark it on the Mac's compute units.

    python -m midframe_ml.export --checkpoint runs/x/best.pt --width 960 --height 544 --out exports/midnet.mlpackage
    python -m midframe_ml.export --random --bench          # architecture speed check, untrained
"""
from __future__ import annotations

import argparse
import copy
import time
from pathlib import Path

import numpy as np
import torch

from .student import MidNet, MidNetV2, build_student, count_params


class _Wrapped(torch.nn.Module):
    """Core ML-friendly signature with one tensor for flow, mask, and optional confidence."""

    def __init__(self, net: MidNet | MidNetV2):
        super().__init__()
        self.net = net

    def forward(self, img0, img1, t):
        flow, mask, conf = self.net(img0, img1, t, return_confidence=True)
        return torch.cat((flow, mask, conf), 1) if conf is not None else torch.cat((flow, mask), 1)


class _WrappedMidpoint(torch.nn.Module):
    """Core ML-friendly signature for midpoint-only models (no t input)."""

    def __init__(self, net: MidNetV2):
        super().__init__()
        self.net = net

    def forward(self, img0, img1):
        flow, mask, conf = self.net(img0, img1, return_confidence=True)
        return torch.cat((flow, mask, conf), 1) if conf is not None else torch.cat((flow, mask), 1)


def export(net: MidNet | MidNetV2, width: int, height: int, out: Path, images: bool = True):
    """images=True: img0/img1 are 32BGRA pixel buffers (what Midframe feeds it; Core ML converts
    on the way in). images=False: float tensors in [0,1] (for testing from Python)."""
    import coremltools as ct

    deploy_net = copy.deepcopy(net).eval().float()
    if hasattr(deploy_net, "fuse_for_deploy"):
        deploy_net.fuse_for_deploy()
    midpoint_only = bool(getattr(deploy_net, "midpoint_only", False))
    img_ex = torch.rand(1, 3, height, width)
    if midpoint_only:
        ex = (img_ex, torch.rand(1, 3, height, width))
        traced = torch.jit.trace(_WrappedMidpoint(deploy_net).eval(), ex)
        ct_inputs = [
            ct.ImageType(name=n, shape=img_ex.shape, scale=1 / 255.0, color_layout=ct.colorlayout.RGB)
            if images else ct.TensorType(name=n, shape=img_ex.shape)
            for n in ("img0", "img1")
        ]
    else:
        t_ex = torch.full((1, 1, 1, 1), 0.5)
        ex = (img_ex, torch.rand(1, 3, height, width), t_ex)
        traced = torch.jit.trace(_Wrapped(deploy_net).eval(), ex)
        ct_inputs = [
            *(ct.ImageType(name=n, shape=img_ex.shape, scale=1 / 255.0, color_layout=ct.colorlayout.RGB)
              if images else ct.TensorType(name=n, shape=img_ex.shape)
              for n in ("img0", "img1")),
            ct.TensorType(name="t", shape=t_ex.shape),
        ]
    model = ct.convert(
        traced,
        inputs=ct_inputs,
        outputs=[ct.TensorType(name="flow_mask", dtype=np.float16)],
        minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT16,
        convert_to="mlprogram",
    )
    fields = (
        "flows to frame 0/1, blend mask, and confidence"
        if deploy_net.confidence_head
        else "flows to frame 0/1 and blend mask"
    )
    model.short_description = f"Midframe {type(deploy_net).__name__}: {fields} at 1/4 resolution"
    out.parent.mkdir(parents=True, exist_ok=True)
    model.save(str(out))
    return out


def bench(path: Path, width: int, height: int, runs: int = 30):
    import coremltools as ct
    from PIL import Image

    spec = ct.models.utils.load_spec(str(path))
    input_names = {i.name for i in spec.description.input}
    rnd = lambda: Image.fromarray((np.random.rand(height, width, 3) * 255).astype(np.uint8))
    feeds = {"img0": rnd(), "img1": rnd()}
    if "t" in input_names:
        feeds["t"] = np.full((1, 1, 1, 1), 0.5, np.float32)
    for name, cu in [("Neural Engine (+CPU)", ct.ComputeUnit.CPU_AND_NE), ("GPU (+CPU)", ct.ComputeUnit.CPU_AND_GPU),
                     ("all", ct.ComputeUnit.ALL)]:
        m = ct.models.MLModel(str(path), compute_units=cu)
        for _ in range(5):
            m.predict(feeds)
        times = []
        for _ in range(runs):
            t0 = time.perf_counter()
            m.predict(feeds)
            times.append((time.perf_counter() - t0) * 1000)
        print(f"  {name:22s} median {np.median(times):6.2f} ms  mean {np.mean(times):6.2f} ms")


def _parse_widths(raw: str | None) -> tuple[int, ...] | None:
    if not raw:
        return None
    return tuple(int(x.strip()) for x in raw.split(","))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--checkpoint", type=Path)
    ap.add_argument("--random", action="store_true", help="untrained weights (speed check)")
    ap.add_argument("--arch", choices=("v1", "v2"), default=None, help="student architecture (auto-detected from checkpoint)")
    ap.add_argument("--widths", type=str, default=None, help="comma-separated channel widths")
    ap.add_argument("--confidence-head", action="store_true", help="include the confidence channel with --random")
    ap.add_argument("--midpoint-only", action="store_true", help="export midpoint-only model without t input (v2)")
    ap.add_argument("--width", type=int, default=960)
    ap.add_argument("--height", type=int, default=544)
    ap.add_argument("--out", type=Path, default=Path("exports/midnet.mlpackage"))
    ap.add_argument("--bench", action="store_true")
    ap.add_argument("--tensor-inputs", action="store_true", help="float tensor inputs instead of images")
    a = ap.parse_args()
    cli_widths = _parse_widths(a.widths)
    if a.checkpoint:
        state = torch.load(a.checkpoint, map_location="cpu", weights_only=False)
        weights = state.get("student", state)
        arch = a.arch or state.get("arch", "v1")
        widths = cli_widths or (tuple(state["widths"]) if "widths" in state else None)
        head_key = "head2.weight" if arch == "v2" else "head.weight"
        head_w = weights.get(head_key)
        confidence_head = (
            a.confidence_head
            or state.get("confidence_head", False)
            or (head_w is not None and head_w.shape[0] == 6)
        )
        midpoint_only = a.midpoint_only or state.get("midpoint_only", False)
        net = build_student(
            arch=arch,
            widths=widths,
            confidence_head=confidence_head,
            midpoint_only=midpoint_only,
        )
        net.load_compatible_state_dict(weights)
    elif a.random:
        arch = a.arch or "v1"
        net = build_student(
            arch=arch,
            widths=cli_widths,
            confidence_head=a.confidence_head,
            midpoint_only=a.midpoint_only,
        )
    else:
        ap.error("--checkpoint or --random required")
    print(f"{type(net).__name__}: {count_params(net) / 1e6:.2f} M parameters, input {a.width}x{a.height}")
    export(net, a.width, a.height, a.out, images=not a.tensor_inputs)
    print(f"exported {a.out}")
    if a.bench and not a.tensor_inputs:
        bench(a.out, a.width, a.height)


if __name__ == "__main__":
    main()
