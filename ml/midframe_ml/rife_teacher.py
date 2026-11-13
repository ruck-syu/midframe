"""RIFE 4.25 as a frozen teacher for distillation.

The IFNet architecture below is adapted from Practical-RIFE
(https://github.com/hzwer/Practical-RIFE), MIT License, Copyright (c) 2021 hzwer.
Only inference is kept. Weights are downloaded by scripts/setup_teacher.sh and loaded with
`weights_only=True` (no pickled code is executed).

Outputs use the same representation as Midframe's warp: for an in-between time t,
`flow[:, 0:2]` points from the in-between frame to frame 0, `flow[:, 2:4]` to frame 1 (pixels),
and `mask` (0..1) is the weight of the warped frame 0 in the blend.
"""
from __future__ import annotations

from pathlib import Path

import torch
import torch.nn as nn
import torch.nn.functional as F

from .warp import backward_warp


def _conv(cin, cout, k=3, s=1, p=1, d=1):
    return nn.Sequential(nn.Conv2d(cin, cout, k, s, p, dilation=d, bias=True), nn.LeakyReLU(0.2, True))


class _Head(nn.Module):
    def __init__(self):
        super().__init__()
        self.cnn0 = nn.Conv2d(3, 16, 3, 2, 1)
        self.cnn1 = nn.Conv2d(16, 16, 3, 1, 1)
        self.cnn2 = nn.Conv2d(16, 16, 3, 1, 1)
        self.cnn3 = nn.ConvTranspose2d(16, 4, 4, 2, 1)
        self.relu = nn.LeakyReLU(0.2, True)

    def forward(self, x):
        x = self.relu(self.cnn0(x))
        x = self.relu(self.cnn1(x))
        x = self.relu(self.cnn2(x))
        return self.cnn3(x)


class _ResConv(nn.Module):
    def __init__(self, c):
        super().__init__()
        self.conv = nn.Conv2d(c, c, 3, 1, 1)
        self.beta = nn.Parameter(torch.ones((1, c, 1, 1)))
        self.relu = nn.LeakyReLU(0.2, True)

    def forward(self, x):
        return self.relu(self.conv(x) * self.beta + x)


class _IFBlock(nn.Module):
    def __init__(self, cin, c=64):
        super().__init__()
        self.conv0 = nn.Sequential(_conv(cin, c // 2, 3, 2, 1), _conv(c // 2, c, 3, 2, 1))
        self.convblock = nn.Sequential(*[_ResConv(c) for _ in range(8)])
        self.lastconv = nn.Sequential(nn.ConvTranspose2d(c, 4 * 13, 4, 2, 1), nn.PixelShuffle(2))

    def forward(self, x, flow=None, scale=1.0):
        x = F.interpolate(x, scale_factor=1.0 / scale, mode="bilinear", align_corners=False)
        if flow is not None:
            flow = F.interpolate(flow, scale_factor=1.0 / scale, mode="bilinear", align_corners=False) / scale
            x = torch.cat((x, flow), 1)
        feat = self.convblock(self.conv0(x))
        tmp = F.interpolate(self.lastconv(feat), scale_factor=scale, mode="bilinear", align_corners=False)
        return tmp[:, :4] * scale, tmp[:, 4:5], tmp[:, 5:]


class _IFNet(nn.Module):
    def __init__(self):
        super().__init__()
        self.block0 = _IFBlock(7 + 8, c=192)
        self.block1 = _IFBlock(8 + 4 + 8 + 8, c=128)
        self.block2 = _IFBlock(8 + 4 + 8 + 8, c=96)
        self.block3 = _IFBlock(8 + 4 + 8 + 8, c=64)
        self.block4 = _IFBlock(8 + 4 + 8 + 8, c=32)
        self.encode = _Head()

    def forward(self, img0, img1, t, scale_list):
        f0, f1 = self.encode(img0), self.encode(img1)
        flow = mask = feat = None
        w0, w1 = img0, img1
        for i, block in enumerate([self.block0, self.block1, self.block2, self.block3, self.block4]):
            if flow is None:
                flow, mask, feat = block(torch.cat((img0, img1, f0, f1, t), 1), None, scale=scale_list[i])
            else:
                wf0, wf1 = backward_warp(f0, flow[:, :2]), backward_warp(f1, flow[:, 2:4])
                fd, mask, feat = block(torch.cat((w0, w1, wf0, wf1, t, mask, feat), 1), flow, scale=scale_list[i])
                flow = flow + fd
            w0, w1 = backward_warp(img0, flow[:, :2]), backward_warp(img1, flow[:, 2:4])
        return flow, torch.sigmoid(mask)


class RIFETeacher(nn.Module):
    """Frozen RIFE 4.25. Inputs are (B,3,H,W) in [0,1]; any H, W (padded internally)."""

    def __init__(self, weights: Path):
        super().__init__()
        self.net = _IFNet()
        state = torch.load(weights, map_location="cpu", weights_only=True)
        state = {k.replace("module.", ""): v for k, v in state.items()}
        missing, unexpected = self.net.load_state_dict(state, strict=False)
        # The checkpoint also holds training-only modules (teacher block, caltime); ignore those.
        unexpected = [k for k in unexpected if not k.startswith(("teacher.", "caltime."))]
        if missing or unexpected:
            raise RuntimeError(f"RIFE weights mismatch: missing={missing[:5]} unexpected={unexpected[:5]}")
        self.eval().requires_grad_(False)

    @torch.no_grad()
    def forward(self, img0: torch.Tensor, img1: torch.Tensor, t: float | torch.Tensor = 0.5, scale: float = 1.0):
        """Returns (flow (B,4,H,W) in px, mask (B,1,H,W), merged (B,3,H,W))."""
        b, _, h, w = img0.shape
        pad = max(128, int(128 / scale))
        ph, pw = (pad - h % pad) % pad, (pad - w % pad) % pad
        x0 = F.pad(img0, (0, pw, 0, ph))
        x1 = F.pad(img1, (0, pw, 0, ph))
        if not torch.is_tensor(t):
            t = torch.full((b, 1, 1, 1), float(t), device=img0.device, dtype=img0.dtype)
        tt = t.view(b, 1, 1, 1).expand(b, 1, x0.shape[2], x0.shape[3])
        scale_list = [16 / scale, 8 / scale, 4 / scale, 2 / scale, 1 / scale]
        flow, mask = self.net(x0, x1, tt, scale_list)
        flow, mask = flow[:, :, :h, :w], mask[:, :, :h, :w]
        merged = backward_warp(img0, flow[:, :2]) * mask + backward_warp(img1, flow[:, 2:4]) * (1 - mask)
        return flow, mask, merged
