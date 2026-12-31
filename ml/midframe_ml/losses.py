"""Image reconstruction losses and validation metrics for MidNet."""
from __future__ import annotations

from collections.abc import Callable

import torch
import torch.nn.functional as F


def charbonnier(x: torch.Tensor, y: torch.Tensor, eps: float = 1e-3) -> torch.Tensor:
    return ((x - y).square() + eps ** 2).sqrt().mean()


def laplacian_loss(x: torch.Tensor, y: torch.Tensor, levels: int = 4) -> torch.Tensor:
    loss = x.new_zeros(())
    for _ in range(levels):
        if min(x.shape[-2:]) < 2:
            break
        xd, yd = F.avg_pool2d(x, 2), F.avg_pool2d(y, 2)
        x_detail = x - F.interpolate(xd, size=x.shape[-2:], mode="bilinear", align_corners=False)
        y_detail = y - F.interpolate(yd, size=y.shape[-2:], mode="bilinear", align_corners=False)
        loss = loss + (x_detail - y_detail).abs().mean()
        x, y = xd, yd
    return loss


def motion_weighted_charbonnier(
    out: torch.Tensor, target: torch.Tensor, x0: torch.Tensor, x1: torch.Tensor,
    alpha: float = 3.0, eps: float = 1e-3,
) -> torch.Tensor:
    weight = 1.0 + alpha * (x0 - x1).abs().mean(dim=1, keepdim=True).detach()
    weight = weight / weight.mean().clamp_min(1e-6)
    return (weight * ((out - target).square() + eps ** 2).sqrt()).mean()


def ternary_census_loss(x: torch.Tensor, y: torch.Tensor, eps: float = 0.01) -> torch.Tensor:
    def census(img: torch.Tensor) -> torch.Tensor:
        weights = img.new_tensor((0.299, 0.587, 0.114)).view(1, 3, 1, 1)
        luma = (img * weights).sum(dim=1, keepdim=True)
        neighbors = F.unfold(F.pad(luma, (1, 1, 1, 1), mode="replicate"), kernel_size=3)
        diff = neighbors - luma.flatten(2)
        return diff * (diff.square() + eps ** 2).rsqrt()

    return F.l1_loss(census(x), census(y))


def edge_aware_flow_smoothness(flow: torch.Tensor, img: torch.Tensor, beta: float = 10.0) -> torch.Tensor:
    img = F.interpolate(img, size=flow.shape[-2:], mode="area")
    losses = []
    for axis in (-1, -2):
        if flow.shape[axis] > 1:
            weight = (-beta * img.diff(dim=axis).abs().mean(dim=1, keepdim=True)).exp()
            losses.append((flow.diff(dim=axis).abs() * weight).mean())
    return torch.stack(losses).mean() if losses else flow.sum() * 0.0


def multiscale_photometric_loss(
    aux_scales: list[tuple[torch.Tensor, torch.Tensor]],
    x0: torch.Tensor, x1: torch.Tensor, target: torch.Tensor,
    synthesize_fn: Callable[..., tuple[torch.Tensor, torch.Tensor, torch.Tensor]],
) -> torch.Tensor:
    h, w = target.shape[-2:]
    losses = []
    for flow, mask in aux_scales:
        sh, sw = flow.shape[-2:]
        a, c, truth = (F.interpolate(x, size=(sh, sw), mode="area") for x in (x0, x1, target))
        scale = a.new_tensor((sw / w, sh / h, sw / w, sh / h)).view(1, 4, 1, 1)
        flow, mask = flow.to(a.dtype) * scale, mask.to(a.dtype)
        if min(sh, sw) == 1:
            # The gather warp normalizes by size - 1. Duplicate singleton axes at the border.
            shape = (-1, -1, max(sh, 2), max(sw, 2))
            a, c, flow, mask = (x.expand(shape) for x in (a, c, flow, mask))
        out, _, _ = synthesize_fn(a, c, flow, mask)
        out = out[..., :sh, :sw]
        losses.append(charbonnier(out, truth))
    return torch.stack(losses).mean() if losses else target.new_zeros(())


@torch.no_grad()
def moving_and_tail_metrics(
    out: torch.Tensor, target: torch.Tensor, x0: torch.Tensor, x1: torch.Tensor,
    tile: int = 64, motion_threshold: float = 0.02,
) -> dict[str, float]:
    """Pool moving-pixel errors and average the per-frame worst tile tails."""
    pixel_mse = (out.float().clamp(0, 1) - target).square().mean(dim=1, keepdim=True)
    moving = (x0 - x1).abs().amax(dim=1, keepdim=True) > motion_threshold
    full_mse = pixel_mse.mean()
    count = moving.sum()
    moving_mse = torch.where(count > 0, (pixel_mse * moving).sum() / count.clamp_min(1), full_mse)

    # Eval.swift includes partial edge tiles and uses tiles with at least 16 moving pixels.
    # For a frame without any such tiles, use all tiles so the score stays defined.
    tile_size = tuple(min(tile, size) for size in pixel_mse.shape[-2:])
    tile_mse = F.avg_pool2d(pixel_mse, tile_size, stride=tile_size, ceil_mode=True).flatten(1)
    moving_per_tile = F.avg_pool2d(moving.float(), tile_size, stride=tile_size,
                                  ceil_mode=True, divisor_override=1).flatten(1)
    eligible = moving_per_tile >= 16
    eligible = eligible | ~eligible.any(dim=1, keepdim=True)
    tail_count = (eligible.sum(dim=1, keepdim=True) + 19) // 20
    tile_psnr = -10 * tile_mse.clamp_min(1e-10).log10()
    sorted_scores = tile_psnr.masked_fill(~eligible, float("inf")).sort(dim=1).values
    in_tail = torch.arange(tile_mse.shape[1], device=out.device) < tail_count
    worst_psnr = (sorted_scores.masked_fill(~in_tail, 0).sum(dim=1, keepdim=True) / tail_count).mean()
    full_psnr = -10 * full_mse.clamp_min(1e-10).log10()
    moving_psnr = -10 * moving_mse.clamp_min(1e-10).log10()
    return {"psnr": full_psnr.item(), "moving_psnr": moving_psnr.item(), "worst5_psnr": worst_psnr.item()}
