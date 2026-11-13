"""Backward warping, matching Midframe's Metal gather-warp (bilinear, clamp to edge)."""
from __future__ import annotations

import torch
import torch.nn.functional as F

_grids: dict[tuple, torch.Tensor] = {}


def backward_warp(img: torch.Tensor, flow: torch.Tensor) -> torch.Tensor:
    """Sample `img` at p + flow(p). img (B,C,H,W); flow (B,2,H,W) in pixels (x, y)."""
    b, _, h, w = flow.shape
    key = (flow.device, flow.dtype, h, w)
    if key not in _grids:
        ys, xs = torch.meshgrid(
            torch.linspace(-1.0, 1.0, h, device=flow.device, dtype=flow.dtype),
            torch.linspace(-1.0, 1.0, w, device=flow.device, dtype=flow.dtype),
            indexing="ij",
        )
        _grids[key] = torch.stack((xs, ys), 0).unsqueeze(0)
    norm = torch.cat((flow[:, 0:1] / ((w - 1) / 2), flow[:, 1:2] / ((h - 1) / 2)), 1)
    # Clamping coordinates to the image is exactly "border" padding for bilinear sampling with
    # align_corners=True, and works on backends without border mode (MPS, Core ML).
    grid = (_grids[key] + norm).clamp(-1.0, 1.0).permute(0, 2, 3, 1)
    return F.grid_sample(img, grid, mode="bilinear", padding_mode="zeros", align_corners=True)
