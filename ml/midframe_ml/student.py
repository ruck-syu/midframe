"""MidNet: Midframe's real-time interpolation network (the distillation student).

Given frames A and B and a time t in (0, 1), predicts at 1/4 of its input resolution:
  flow[:, 0:2]  from the in-between frame (time t) to A, in input pixels (x, y)
  flow[:, 2:4]  from the in-between frame to B
  mask          weight of warped A in the blend (0..1)
This is the representation RIFE uses, and exactly what Midframe's Metal gather-warp consumes:
    out(p) = mask(p)·A(p + flow_A(p)) + (1 − mask(p))·B(p + flow_B(p))

The network is plain convolutions, LeakyReLU and bilinear upsampling — no warping or sampling
inside — so Core ML can place all of it on the Apple Neural Engine, leaving the GPU to the game.
"""
from __future__ import annotations

import torch
import torch.nn as nn
import torch.nn.functional as F

from .warp import backward_warp


def conv(cin, cout, stride=1):
    return nn.Sequential(nn.Conv2d(cin, cout, 3, stride, 1), nn.LeakyReLU(0.2, inplace=True))


class ResConv(nn.Module):
    def __init__(self, c):
        super().__init__()
        self.conv = nn.Conv2d(c, c, 3, 1, 1)
        self.act = nn.LeakyReLU(0.2, inplace=True)

    def forward(self, x):
        return self.act(x + self.conv(x))


class MidNet(nn.Module):
    FLOW_SCALE = 16.0   # output units → input pixels; keeps raw outputs small

    def __init__(self, widths=(24, 48, 96, 128, 160)):
        super().__init__()
        c1, c2, c3, c4, c5 = widths
        self.enc1 = nn.Sequential(conv(7, c1, 2), conv(c1, c1))                     # 1/2
        self.enc2 = nn.Sequential(conv(c1, c2, 2), conv(c2, c2))                    # 1/4
        self.enc3 = nn.Sequential(conv(c2, c3, 2), ResConv(c3), ResConv(c3))        # 1/8
        self.enc4 = nn.Sequential(conv(c3, c4, 2), ResConv(c4), ResConv(c4))        # 1/16
        self.enc5 = nn.Sequential(conv(c4, c5, 2), ResConv(c5), ResConv(c5), ResConv(c5))  # 1/32
        self.dec4 = nn.Sequential(conv(c5 + c4, c4), ResConv(c4))
        self.dec3 = nn.Sequential(conv(c4 + c3, c3), ResConv(c3))
        self.dec2 = nn.Sequential(conv(c3 + c2, c2), conv(c2, c2))
        self.head = nn.Conv2d(c2, 5, 3, 1, 1)
        nn.init.zeros_(self.head.weight)
        nn.init.zeros_(self.head.bias)

    @staticmethod
    def _up(x, like):
        return F.interpolate(x, size=like.shape[-2:], mode="bilinear", align_corners=False)

    def forward(self, img0: torch.Tensor, img1: torch.Tensor, t: torch.Tensor):
        """img0, img1: (B,3,H,W) in [0,1], H and W multiples of 32. t: (B,1,1,1).
        Returns flow (B,4,H/4,W/4) in input pixels and mask (B,1,H/4,W/4)."""
        tt = t.expand(-1, 1, img0.shape[2], img0.shape[3])
        x = torch.cat((img0 - 0.5, img1 - 0.5, tt - 0.5), 1)
        e1 = self.enc1(x)
        e2 = self.enc2(e1)
        e3 = self.enc3(e2)
        e4 = self.enc4(e3)
        e5 = self.enc5(e4)
        d4 = self.dec4(torch.cat((self._up(e5, e4), e4), 1))
        d3 = self.dec3(torch.cat((self._up(d4, e3), e3), 1))
        d2 = self.dec2(torch.cat((self._up(d3, e2), e2), 1))
        out = self.head(d2)
        return out[:, :4] * self.FLOW_SCALE, torch.sigmoid(out[:, 4:5])


def synthesize(img0, img1, flow, mask):
    """The Metal shader's job, in PyTorch: upsample the 1/4-res outputs and gather-warp."""
    h, w = img0.shape[-2:]
    flow_up = F.interpolate(flow, size=(h, w), mode="bilinear", align_corners=False)
    mask_up = F.interpolate(mask, size=(h, w), mode="bilinear", align_corners=False)
    w0 = backward_warp(img0, flow_up[:, 0:2])
    w1 = backward_warp(img1, flow_up[:, 2:4])
    return w0 * mask_up + w1 * (1 - mask_up), flow_up, mask_up


def count_params(m: nn.Module) -> int:
    return sum(p.numel() for p in m.parameters())
