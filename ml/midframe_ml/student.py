"""MidNet: Midframe's real-time interpolation network (the distillation student).

Given frames A and B and a time t in (0, 1), predicts at 1/4 of its input resolution:
  flow[:, 0:2]  from the in-between frame (time t) to A, in input pixels (x, y)
  flow[:, 2:4]  from the in-between frame to B
  mask          weight of warped A in the blend (0..1)
  confidence    optional estimate of low synthesis error (0..1)
This is the representation RIFE uses, and exactly what Midframe's Metal gather-warp consumes:
    out(p) = mask(p)·A(p + flow_A(p)) + (1 − mask(p))·B(p + flow_B(p))

The network is plain convolutions, LeakyReLU and bilinear upsampling — no warping or sampling
inside — so Core ML can place all of it on the Apple Neural Engine, leaving the GPU to the game.
"""
from __future__ import annotations

from copy import copy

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


class RepConv(nn.Module):
    """Structural re-parameterized conv: 3x3 (+ dilation) + 1x1 + identity -> LeakyReLU(0.2).

    Calling fuse() algebraically collapses all branches into a single Conv2d(3x3) for deploy.
    """

    def __init__(self, cin: int, cout: int, stride: int = 1, dilation: int = 1):
        super().__init__()
        self.cin = cin
        self.cout = cout
        self.stride = stride
        self.dilation = dilation
        self.has_identity = (cin == cout and stride == 1)
        self.fused = False
        self.conv3x3 = nn.Conv2d(
            cin, cout, 3, stride=stride, padding=dilation, dilation=dilation, bias=True
        )
        self.conv1x1 = nn.Conv2d(cin, cout, 1, stride=stride, padding=0, bias=True)
        self.act = nn.LeakyReLU(0.2, inplace=True)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        if self.fused:
            return self.act(self.conv3x3(x))
        out = self.conv3x3(x) + self.conv1x1(x)
        if self.has_identity:
            out = out + x
        return self.act(out)

    @torch.no_grad()
    def fuse(self) -> None:
        if self.fused:
            return
        w = self.conv3x3.weight.detach().clone()
        b = self.conv3x3.bias.detach().clone()
        w[:, :, 1:2, 1:2] += self.conv1x1.weight.detach()
        b += self.conv1x1.bias.detach()
        if self.has_identity:
            idx = torch.arange(self.cin, device=w.device)
            w[idx, idx, 1, 1] += 1.0
        self.conv3x3.weight.copy_(w)
        self.conv3x3.bias.copy_(b)
        del self.conv1x1
        self.fused = True


class PureANECostVolume(nn.Module):
    """ANE-native cosine correlation cost volume using only normalize, pad, slice, mul, sum, cat."""

    def __init__(self, radius: int = 2):
        super().__init__()
        if radius < 0:
            raise ValueError(f"radius must be non-negative, got {radius}")
        self.radius = radius

    @property
    def out_channels(self) -> int:
        return (2 * self.radius + 1) ** 2

    def forward(self, f0: torch.Tensor, f1: torch.Tensor) -> torch.Tensor:
        r = self.radius
        f0_n = F.normalize(f0, dim=1, eps=1e-5)
        f1_n = F.normalize(f1, dim=1, eps=1e-5)
        if r == 0:
            return (f0_n * f1_n).sum(dim=1, keepdim=True)
        f1_pad = F.pad(f1_n, (r, r, r, r), mode="constant", value=0.0)
        corrs = []
        span = 2 * r
        for dy in range(-r, r + 1):
            y0 = dy + r
            y1 = None if y0 == span else y0 - span
            for dx in range(-r, r + 1):
                x0 = dx + r
                x1 = None if x0 == span else x0 - span
                corrs.append((f0_n * f1_pad[:, :, y0:y1, x0:x1]).sum(dim=1, keepdim=True))
        return torch.cat(corrs, dim=1)


class MidNet(nn.Module):
    FLOW_SCALE = 16.0   # output units → input pixels; keeps raw outputs small

    def __init__(self, widths=(24, 48, 96, 128, 160), confidence_head: bool = False):
        super().__init__()
        self.confidence_head = confidence_head
        c1, c2, c3, c4, c5 = widths
        self.enc1 = nn.Sequential(conv(7, c1, 2), conv(c1, c1))                     # 1/2
        self.enc2 = nn.Sequential(conv(c1, c2, 2), conv(c2, c2))                    # 1/4
        self.enc3 = nn.Sequential(conv(c2, c3, 2), ResConv(c3), ResConv(c3))        # 1/8
        self.enc4 = nn.Sequential(conv(c3, c4, 2), ResConv(c4), ResConv(c4))        # 1/16
        self.enc5 = nn.Sequential(conv(c4, c5, 2), ResConv(c5), ResConv(c5), ResConv(c5))  # 1/32
        self.dec4 = nn.Sequential(conv(c5 + c4, c4), ResConv(c4))
        self.dec3 = nn.Sequential(conv(c4 + c3, c3), ResConv(c3))
        self.dec2 = nn.Sequential(conv(c3 + c2, c2), conv(c2, c2))
        self.head = nn.Conv2d(c2, 6 if confidence_head else 5, 3, 1, 1)
        nn.init.zeros_(self.head.weight)
        nn.init.zeros_(self.head.bias)
        if confidence_head:
            nn.init.constant_(self.head.bias[5:6], 2.0)

    def load_compatible_state_dict(self, state_dict, strict=True):
        """Load a matching checkpoint or initialize confidence when upgrading a legacy head."""
        if self.confidence_head:
            state_dict = copy(state_dict)
            for name, param, confidence_init in (("head.weight", self.head.weight, 0.0),
                                                  ("head.bias", self.head.bias, 2.0)):
                tensor = state_dict.get(name)
                if tensor is not None and tensor.shape == param[:5].shape:
                    confidence = tensor.new_full((1, *tensor.shape[1:]), confidence_init)
                    state_dict[name] = torch.cat((tensor, confidence), dim=0)
        return self.load_state_dict(state_dict, strict=strict)

    @staticmethod
    def _up(x, like):
        return F.interpolate(x, size=like.shape[-2:], mode="bilinear", align_corners=False)

    def forward(self, img0: torch.Tensor, img1: torch.Tensor, t: torch.Tensor, return_confidence: bool = False):
        """img0, img1: (B,3,H,W) in [0,1], H and W multiples of 32. t: (B,1,1,1).
        Returns flow (B,4,H/4,W/4) in input pixels and mask (B,1,H/4,W/4).
        When requested, a third result holds confidence with the mask's shape, or None."""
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
        flow, mask = out[:, :4] * self.FLOW_SCALE, torch.sigmoid(out[:, 4:5])
        if return_confidence:
            confidence = torch.sigmoid(out[:, 5:6]) if self.confidence_head else None
            return flow, mask, confidence
        return flow, mask


class MidNetV2(nn.Module):
    """ANE-tuned coarse-to-fine interpolation network with RepConv and pure-ANE cost volumes."""

    FLOW_SCALE = 16.0
    DEFAULT_WIDTHS = (16, 32, 64, 128, 192)

    def __init__(
        self,
        widths: tuple[int, ...] = DEFAULT_WIDTHS,
        confidence_head: bool = True,
        midpoint_only: bool = True,
    ):
        super().__init__()
        if len(widths) != 5:
            raise ValueError(f"Expected 5 widths, got {widths}")
        self.widths = tuple(widths)
        self.confidence_head = confidence_head
        self.midpoint_only = midpoint_only
        c1, c2, c3, c4, c5 = self.widths
        extra_t = 0 if midpoint_only else 1

        # Shared Siamese encoder (1/2, 1/4, 1/8, 1/16) — run as batch=2 on ANE
        self.enc1 = nn.Sequential(RepConv(3, c1, stride=2))
        self.enc2 = nn.Sequential(RepConv(c1, c2, stride=2))
        self.enc3 = nn.Sequential(RepConv(c2, c3, stride=2), RepConv(c3, c3))
        self.enc4 = nn.Sequential(RepConv(c3, c4, stride=2), RepConv(c4, c4))

        # Learned compact descriptors keep pure-ANE cost volumes fast while preserving full radius
        p4 = min(32, c4)
        p3 = min(32, c3)
        self.proj4 = nn.Conv2d(c4, p4, 1)
        self.proj3 = nn.Conv2d(c3, p3, 1)
        self.cv4 = PureANECostVolume(radius=3)  # 49 ch at 1/16 (±48 input px)
        self.cv3 = PureANECostVolume(radius=1)  # 9 ch at 1/8  (±8 input px refinement)

        # Bottleneck at 1/32 with dilated RepConv context
        c4_in = self.cv4.out_channels + 3 * c4 + extra_t
        self.c4_fuse = nn.Sequential(nn.Conv2d(c4_in, c4, 1), nn.LeakyReLU(0.2, inplace=True))
        self.enc5 = nn.Sequential(
            RepConv(c4, c5, stride=2),
            RepConv(c5, c5, dilation=1),
            RepConv(c5, c5, dilation=2),
        )

        # Coarse-to-fine residual decoders
        self.dec4 = nn.Sequential(RepConv(c5 + c4, c4), RepConv(c4, c4))
        self.head4 = nn.Conv2d(c4, 5, 3, 1, 1)

        c3_in = self.cv3.out_channels + c4 + 3 * c3 + 4 + extra_t
        self.dec3 = nn.Sequential(RepConv(c3_in, c3), RepConv(c3, c3))
        self.head3 = nn.Conv2d(c3, 5, 3, 1, 1)

        c2_in = c3 + 3 * c2 + 4 + extra_t
        self.dec2 = nn.Sequential(RepConv(c2_in, c2))
        self.head2 = nn.Conv2d(c2, 6 if confidence_head else 5, 3, 1, 1)

        for head in (self.head4, self.head3, self.head2):
            nn.init.zeros_(head.weight)
            nn.init.zeros_(head.bias)
        if confidence_head:
            nn.init.constant_(self.head2.bias[5:6], 2.0)

    def _encode(self, x: torch.Tensor):
        f1 = self.enc1(x)
        f2 = self.enc2(f1)
        f3 = self.enc3(f2)
        f4 = self.enc4(f3)
        return f2, f3, f4

    @staticmethod
    def _up(x: torch.Tensor, like: torch.Tensor) -> torch.Tensor:
        return F.interpolate(x, size=like.shape[-2:], mode="bilinear", align_corners=False)

    def fuse_for_deploy(self) -> MidNetV2:
        for m in self.modules():
            if isinstance(m, RepConv):
                m.fuse()
        return self

    def load_compatible_state_dict(self, state_dict, strict: bool = True):
        """Load a matching checkpoint or initialize confidence when upgrading a 5-ch head2."""
        if self.confidence_head:
            state_dict = copy(state_dict)
            for name, param, confidence_init in (
                ("head2.weight", self.head2.weight, 0.0),
                ("head2.bias", self.head2.bias, 2.0),
            ):
                tensor = state_dict.get(name)
                if tensor is not None and tensor.shape == param[:5].shape:
                    confidence = tensor.new_full((1, *tensor.shape[1:]), confidence_init)
                    state_dict[name] = torch.cat((tensor, confidence), dim=0)
        return self.load_state_dict(state_dict, strict=strict)

    def forward(
        self,
        img0: torch.Tensor,
        img1: torch.Tensor,
        t: torch.Tensor | None = None,
        return_confidence: bool = False,
        return_aux: bool = False,
    ):
        f2, f3, f4 = self._encode(torch.cat((img0 - 0.5, img1 - 0.5), dim=0))
        f0_2, f1_2 = f2.chunk(2, dim=0)
        f0_3, f1_3 = f3.chunk(2, dim=0)
        f0_4, f1_4 = f4.chunk(2, dim=0)

        t_base = None
        if not self.midpoint_only:
            t_in = img0.new_full((img0.shape[0], 1, 1, 1), 0.5) if t is None else t
            t_base = t_in - 0.5

        cv4 = self.cv4(self.proj4(f0_4), self.proj4(f1_4))
        cv4_parts = [cv4, f0_4, f1_4, f1_4 - f0_4]
        if t_base is not None:
            cv4_parts.append(t_base.expand(-1, 1, f0_4.shape[2], f0_4.shape[3]))
        c4_feat = self.c4_fuse(torch.cat(cv4_parts, dim=1))

        e5 = self.enc5(c4_feat)
        d4 = self.dec4(torch.cat((self._up(e5, f0_4), c4_feat), dim=1))
        out4 = self.head4(d4)
        flow4_raw = out4[:, :4]

        flow4_up = self._up(flow4_raw, f0_3)
        cv3 = self.cv3(self.proj3(f0_3), self.proj3(f1_3))
        cv3_parts = [cv3, self._up(d4, f0_3), f0_3, f1_3, f1_3 - f0_3, flow4_up]
        if t_base is not None:
            cv3_parts.append(t_base.expand(-1, 1, f0_3.shape[2], f0_3.shape[3]))
        d3 = self.dec3(torch.cat(cv3_parts, dim=1))
        out3 = self.head3(d3)
        flow3_raw = flow4_up + out3[:, :4]

        flow3_up = self._up(flow3_raw, f0_2)
        d2_parts = [self._up(d3, f0_2), f0_2, f1_2, f1_2 - f0_2, flow3_up]
        if t_base is not None:
            d2_parts.append(t_base.expand(-1, 1, f0_2.shape[2], f0_2.shape[3]))
        d2 = self.dec2(torch.cat(d2_parts, dim=1))
        out2 = self.head2(d2)
        flow_raw = flow3_up + out2[:, :4]

        flow = flow_raw * self.FLOW_SCALE
        mask = torch.sigmoid(out2[:, 4:5])
        conf = torch.sigmoid(out2[:, 5:6]) if self.confidence_head else None

        if return_aux:
            aux = [
                (flow4_raw * self.FLOW_SCALE, torch.sigmoid(out4[:, 4:5])),
                (flow3_raw * self.FLOW_SCALE, torch.sigmoid(out3[:, 4:5])),
            ]
            return flow, mask, conf, aux
        if return_confidence:
            return flow, mask, conf
        return flow, mask


def build_student(
    arch: str = "v1",
    widths: tuple[int, ...] | None = None,
    confidence_head: bool = False,
    midpoint_only: bool = False,
) -> nn.Module:
    if arch == "v1":
        return MidNet(widths or (24, 48, 96, 128, 160), confidence_head=confidence_head)
    if arch == "v2":
        return MidNetV2(
            widths or MidNetV2.DEFAULT_WIDTHS,
            confidence_head=confidence_head,
            midpoint_only=midpoint_only,
        )
    raise ValueError(f"Unknown student arch: {arch!r}")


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
