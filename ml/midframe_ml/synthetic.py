"""Synthetic training triplets with exact ground truth, for what films rarely show.

The film data is mostly small, smooth motion. Screen content adds:
  * large motion: fast camera pans and objects moving 100+ px per frame (at 960 px width),
  * hard-edged rigid objects (game sprites, UI windows) occluding a moving background,
  * scrolling text (periodic structure that defeats local matching),
  * static overlays (HUD, subtitles, UI chrome) on top of moving content.

Each sample renders the scene independently at the two endpoints and the exact midpoint
(t = 0.5). Pans use integer offsets, and camera warps sample an oversized source crop.
"""
from __future__ import annotations

import math
import random

import numpy as np
import torch
import torch.nn.functional as F

WORDS = ("frame motion vector latency pixel window scroll render the of and to in quick brown fox jumps over "
         "lazy dog HP MP EXP LV ammo health mana quest objective reach point score combo time 0 1 2 3 4 5 6 7 8 9 "
         "settings options menu inventory map party guild chat level boss defeated").split()


def _font(size: int):
    from PIL import ImageFont
    try:
        return ImageFont.load_default(size=size)
    except TypeError:          # old Pillow without sized default font
        for path in ("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", "/System/Library/Fonts/Helvetica.ttc"):
            try:
                return ImageFont.truetype(path, size)
            except OSError:
                pass
        return ImageFont.load_default()


def text_pages(n: int, width: int, height: int, seed: int = 0) -> list[np.ndarray]:
    """Pages of text lines (light or dark theme), HxWx3 uint8."""
    from PIL import Image, ImageDraw
    rng = random.Random(seed)
    pages = []
    for i in range(n):
        dark = i % 2 == 1
        bg = tuple(rng.randint(10, 50) for _ in range(3)) if dark else tuple(rng.randint(225, 255) for _ in range(3))
        img = Image.new("RGB", (width, height), bg)
        d = ImageDraw.Draw(img)
        size = rng.choice([11, 13, 15, 18, 22, 28])
        font = _font(size)
        y = rng.randint(0, size)
        while y < height:
            x = rng.randint(4, 40)
            line = " ".join(rng.choice(WORDS) for _ in range(40))
            fg = tuple(rng.randint(200, 255) for _ in range(3)) if dark else tuple(rng.randint(0, 60) for _ in range(3))
            d.text((x, y), line, fill=fg, font=font)
            y += int(size * rng.uniform(1.3, 1.9))
        pages.append(np.array(img))
    return pages


def overlay_masks(n: int, width: int, height: int, seed: int = 1) -> list[np.ndarray]:
    """HUD-like alpha masks: text snippets and bars, HxW uint8 (0/255) with a 1 px outline channel."""
    from PIL import Image, ImageDraw, ImageFilter
    rng = random.Random(seed)
    out = []
    for _ in range(n):
        m = Image.new("L", (width, height), 0)
        d = ImageDraw.Draw(m)
        for _ in range(rng.randint(1, 4)):
            if rng.random() < 0.7:
                size = rng.choice([12, 14, 16, 20, 26])
                text = " ".join(rng.choice(WORDS) for _ in range(rng.randint(1, 5)))
                if rng.random() < 0.4:
                    text += f" {rng.randint(0, 999)}/{rng.randint(100, 999)}"
                d.text((rng.randint(0, width // 2), rng.randint(0, max(0, height - size))), text, fill=255, font=_font(size))
            else:
                x, y = rng.randint(0, max(0, width - 40)), rng.randint(0, max(0, height - 10))
                bar_width = rng.randint(min(30, width // 2), width // 2)
                d.rectangle((x, y, x + bar_width, y + rng.randint(3, 12)), fill=255)
        mask = np.asarray(m)
        outline = np.asarray(m.filter(ImageFilter.MaxFilter(3)))
        out.append(np.stack((mask, outline)))
    return out


def _hud_overlays(n: int, side: int, seed: int) -> list[np.ndarray]:
    """Translucent screen-space HUDs with a health bar, minimap and text panel."""
    from PIL import Image, ImageDraw

    def px(coords):
        return tuple(round(value * (side - 1)) for value in coords)

    rng = random.Random(seed)
    font = _font(max(6, side // 22))
    overlays = []
    for _ in range(n):
        img = Image.new("RGBA", (side, side))
        draw = ImageDraw.Draw(img)
        alpha = rng.randint(math.ceil(0.3 * 255), math.floor(0.8 * 255))
        panel = (16, 23, 36, alpha)
        ink = (226, 232, 244, alpha)
        accent = (*rng.choice([(84, 214, 150), (109, 191, 243), (240, 190, 96)]), alpha)

        draw.rectangle(px((0.06, 0.06, 0.52, 0.14)), fill=panel)
        draw.rectangle(px((0.08, 0.08, rng.uniform(0.22, 0.50), 0.12)), fill=accent)
        draw.rectangle(px((0.68, 0.06, 0.94, 0.32)), fill=panel)
        draw.line(px((0.70, 0.24, 0.78, 0.24, 0.78, 0.10, 0.92, 0.10)), fill=ink)
        draw.line(px((0.83, 0.30, 0.83, 0.18, 0.92, 0.18)), fill=ink)
        draw.ellipse(px((0.79, 0.19, 0.83, 0.23)), fill=accent)
        draw.rectangle(px((0.06, 0.78, 0.52, 0.93)), fill=panel)
        draw.text(px((0.08, 0.80)), rng.choice(("QUEST", "READY", "ITEMS")), fill=ink, font=font)
        overlays.append(np.array(img))
    return overlays


class Synth:
    """Makes batches of synthetic (a, b, c) crops at t = 0.5 from full real frames."""

    def __init__(self, device, crop: int = 256, max_pan: int = 48, max_obj: int = 60, seed: int = 0):
        self.device, self.crop, self.max_pan, self.max_obj = device, crop, max_pan, max_obj
        self.rng = random.Random(seed)
        side = crop + 2 * max_pan + 8
        self.pages = [torch.from_numpy(p).permute(2, 0, 1).to(device).float() / 255
                      for p in text_pages(12, max(960, side), max(1200, side), seed)]
        self.overlays = [torch.from_numpy(m).to(device).float() / 255 for m in overlay_masks(48, crop, crop, seed + 1)]
        self.huds = [torch.from_numpy(m).permute(2, 0, 1).to(device) for m in _hud_overlays(12, crop, seed + 2)]

    def _even(self, m: int) -> int:
        return 2 * self.rng.randint(-m, m)

    def _layer(self, src: torch.Tensor, g: tuple[int, int], size: int | None = None):
        """A crop of `src` at three times as it pans by g (total over a→c); None if src is too small."""
        size = self.crop if size is None else size
        _, h, w = src.shape
        gx, gy = g
        # the window moves from x0 to x0 - gx; both must fit
        x_lo, x_hi = max(0, gx), w - size + min(0, gx)
        y_lo, y_hi = max(0, gy), h - size + min(0, gy)
        if x_hi < x_lo or y_hi < y_lo:
            return None
        x0, y0 = self.rng.randint(x_lo, x_hi), self.rng.randint(y_lo, y_hi)
        # Content moving by +g on screen means the window over the source moves by -g.
        layers = []
        for k in (0, 1, 2):
            x, y = x0 - gx * k // 2, y0 - gy * k // 2
            layers.append(src[:, y:y + size, x:x + size])
        return layers

    def _coordinates(self, size: int, src: torch.Tensor):
        coords = (torch.arange(size, device=src.device, dtype=src.dtype) + 0.5) * (2 / size) - 1
        return torch.meshgrid(coords, coords, indexing="ij")

    def _squash(self, layers, scale: tuple[float, float]):
        if scale == (1.0, 1.0):
            return layers
        yy, xx = self._coordinates(self.crop, layers[0])
        sx, sy = scale
        ratio = self.crop / layers[0].shape[-1]
        grid = torch.stack((xx * (ratio / sx), yy * (ratio / sy)), dim=-1)
        return F.grid_sample(torch.stack(layers), grid.expand(len(layers), -1, -1, -1), align_corners=False)

    def _camera_layer(self, src: torch.Tensor, size: int, t: float = 0.5):
        """Render zoom, rotation, shear and perspective directly at each time."""
        # This margin covers the largest corner excursion of the transforms below.
        margin = math.ceil(size * 0.25) + 2
        canvas_size = size + 2 * margin
        _, h, w = src.shape
        if min(h, w) < canvas_size:
            return None
        x0, y0 = self.rng.randint(0, w - canvas_size), self.rng.randint(0, h - canvas_size)
        canvas = src[:, y0:y0 + canvas_size, x0:x0 + canvas_size]
        zoom = self.rng.uniform(0.94, 1.06)
        rotation = math.radians(self.rng.uniform(-4, 4))
        shear = self.rng.uniform(-0.06, 0.06)
        perspective_x, perspective_y = (self.rng.uniform(-0.035, 0.035) for _ in range(2))
        # Shift all three grids by the same fraction of a canvas pixel so the midpoint is filtered too.
        offset_x, offset_y = (self.rng.uniform(-0.25, 0.25) * (2 / canvas_size) for _ in range(2))

        yy, xx = self._coordinates(size, src)
        grids = []
        for phase in (-t, 0.0, 1 - t):
            cos, sin = math.cos(rotation * phase), math.sin(rotation * phase)
            perspective = 1 + phase * (perspective_x * xx + perspective_y * yy)
            scale = (size / canvas_size) / (zoom ** phase * perspective)
            x = (cos * xx - sin * yy + shear * phase * yy) * scale
            y = (sin * xx + cos * yy) * scale
            grids.append(torch.stack((x + offset_x, y + offset_y), dim=-1))
        before, midpoint, after = F.grid_sample(canvas.expand(3, -1, -1, -1), torch.stack(grids),
                                                mode="bilinear", align_corners=False)
        return before, midpoint, after

    def _border_pan(self, src: torch.Tensor, size: int, vertical: bool):
        _, h, w = src.shape
        # Even, one-axis shifts shorter than the visible crop keep every target pixel
        # visible in at least one endpoint, including after anisotropic scaling.
        space = (h if vertical else w) - size
        limit = min(4 * self.max_pan, self.crop * 3 // 4, space) // 2
        if limit < 1 or min(h, w) < size:
            return None
        distance = 2 * self.rng.randint(min(self.max_pan + 1, limit), limit)
        shift = self.rng.choice((-distance, distance))
        return (0, shift) if vertical else (shift, 0)

    def _apply_hud(self, layers, margin: int):
        kind = self.rng.random()
        if kind >= 0.65:
            return
        region = slice(margin, margin + self.crop)
        if kind < 0.4:
            mask, outline = self.rng.choice(self.overlays)
            color = self.rng.choice([(1, 1, 1), (1, 0.9, 0.2), (0.3, 1, 0.4), (0.05, 0.05, 0.05)])
            col = torch.tensor(color, dtype=torch.float32, device=self.device).view(3, 1, 1)
            edge = 0.0 if sum(color) > 1.5 else 1.0
            for layer in layers:
                view = layer[:, region, region]
                view.copy_((view * (1 - outline) + edge * outline) * (1 - mask) + col * mask)
        else:
            hud = self.rng.choice(self.huds).float() / 255
            for layer in layers:
                layer[:, region, region].lerp_(hud[:3], hud[3:])

    def _shape(self, h: int, w: int) -> torch.Tensor:
        yy, xx = torch.meshgrid(torch.linspace(-1, 1, h, device=self.device), torch.linspace(-1, 1, w, device=self.device),
                                indexing="ij")
        kind = self.rng.random()
        if kind < 0.4:
            return torch.ones(h, w, device=self.device)
        if kind < 0.75:
            return ((xx ** 2 + yy ** 2) <= 1).float()
        r = 0.6
        return ((torch.clamp(xx.abs() - (1 - r), min=0) ** 2 + torch.clamp(yy.abs() - (1 - r), min=0) ** 2) <= r * r).float()

    def sample(self, frames: list[torch.Tensor]):
        """frames: full (3,H,W) float images in [0,1]. Returns a, b, c (3,crop,crop)."""
        scale = (self.rng.uniform(0.90, 1.10), self.rng.uniform(0.90, 1.10)) if self.rng.random() < 0.4 else (1.0, 1.0)
        margin = math.ceil(self.crop * (1 / min(1.0, *scale) - 1) / 2)
        c = self.crop + 2 * margin
        for _ in range(10):
            text_bg = self.rng.random() < 0.3
            src = self.rng.choice(self.pages) if text_bg else self.rng.choice(frames)
            motion = self.rng.random()
            border_pan = 0.2 <= motion < 0.4 and self.max_pan > 0
            if motion < 0.2:
                layers = self._camera_layer(src, c)
                static = False
            else:
                if border_pan:
                    g = self._border_pan(src, c, vertical=text_bg or self.rng.random() < 0.25)
                elif text_bg and self.rng.random() < 0.7:
                    g = (0, self._even(self.max_pan))
                elif self.rng.random() < 0.25:
                    g = (0, 0)
                else:
                    g = (self._even(self.max_pan), self._even(self.max_pan // 2) if self.rng.random() < 0.5 else 0)
                layers = self._layer(src, g, c) if g is not None else None
                static = g == (0, 0)
            if layers is not None:
                break
        else:
            raise RuntimeError("frames too small for synthetic samples")
        if border_pan:
            # Keep the entering and leaving strips clear so the in-frame side supplies the target.
            return tuple(layer.clamp(0, 1) for layer in self._squash(layers, scale))
        out = [l.clone() for l in layers]

        if self.rng.random() < 0.7 or static:                                 # a moving object
            obj_src = self.rng.choice(frames)
            _, H, W = obj_src.shape
            oh, ow = self.rng.randint(min(32, H), min(150, H)), self.rng.randint(min(32, W), min(150, W))
            y, x = self.rng.randint(0, H - oh), self.rng.randint(0, W - ow)
            patch = obj_src[:, y:y + oh, x:x + ow]
            if self.rng.random() < 0.3:
                patch = patch * self.rng.uniform(0.4, 1.4)              # stand out from the background
            alpha = self._shape(oh, ow)
            v = (self._even(self.max_obj), self._even(self.max_obj))
            px, py = self.rng.randint(-ow // 2, c - ow // 2), self.rng.randint(-oh // 2, c - oh // 2)
            for k in range(3):
                ox, oy = px + v[0] * k // 2, py + v[1] * k // 2
                x0, y0, x1, y1 = max(0, ox), max(0, oy), min(c, ox + ow), min(c, oy + oh)
                if x1 <= x0 or y1 <= y0:
                    continue
                a = alpha[y0 - oy:y1 - oy, x0 - ox:x1 - ox]
                p = patch[:, y0 - oy:y1 - oy, x0 - ox:x1 - ox].clamp(0, 1)
                out[k][:, y0:y1, x0:x1] = out[k][:, y0:y1, x0:x1] * (1 - a) + p * a

        self._apply_hud(out, margin)
        return tuple(o.clamp(0, 1) for o in self._squash(out, scale))

    def batch(self, frames: list[torch.Tensor], n: int):
        samples = [self.sample(frames) for _ in range(n)]
        return [torch.stack([s[j] for s in samples]) for j in range(3)]
