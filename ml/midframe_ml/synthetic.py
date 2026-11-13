"""Synthetic training triplets with exact ground truth, for what films rarely show.

The film data is mostly small, smooth motion. Screen content adds:
  * large motion: fast camera pans and objects moving 100+ px per frame (at 960 px width),
  * hard-edged rigid objects (game sprites, UI windows) occluding a moving background,
  * scrolling text (periodic structure that defeats local matching),
  * static overlays (HUD, subtitles, UI chrome) on top of moving content.

Each sample composes real frames (or rendered text pages) as layers that move by integer
amounts with even totals, so the midpoint (t = 0.5) is rendered exactly, not interpolated.
Everything runs on the training device.
"""
from __future__ import annotations

import random
import string

import numpy as np
import torch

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
        pages.append(np.asarray(img))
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
                d.text((rng.randint(0, width // 2), rng.randint(0, height - size)), text, fill=255, font=_font(size))
            else:
                x, y = rng.randint(0, width - 40), rng.randint(0, height - 10)
                d.rectangle((x, y, x + rng.randint(30, width // 2), y + rng.randint(3, 12)), fill=255)
        mask = np.asarray(m)
        outline = np.asarray(m.filter(ImageFilter.MaxFilter(3)))
        out.append(np.stack((mask, outline)))
    return out


class Synth:
    """Makes batches of synthetic (a, b, c) crops at t = 0.5 from full real frames."""

    def __init__(self, device, crop: int = 256, max_pan: int = 48, max_obj: int = 60, seed: int = 0):
        self.device, self.crop, self.max_pan, self.max_obj = device, crop, max_pan, max_obj
        self.rng = random.Random(seed)
        side = crop + 2 * max_pan + 8
        self.pages = [torch.from_numpy(p).permute(2, 0, 1).to(device).float() / 255
                      for p in text_pages(12, max(960, side), max(1200, side), seed)]
        self.overlays = [torch.from_numpy(m).to(device).float() / 255 for m in overlay_masks(48, crop, crop, seed + 1)]

    def _even(self, m: int) -> int:
        return 2 * self.rng.randint(-m, m)

    def _layer(self, src: torch.Tensor, g: tuple[int, int]):
        """A crop of `src` at three times as it pans by g (total over a→c); None if src is too small."""
        c = self.crop
        _, h, w = src.shape
        gx, gy = g
        # the window moves from x0 to x0 - gx; both must fit
        x_lo, x_hi = max(0, gx), w - c + min(0, gx)
        y_lo, y_hi = max(0, gy), h - c + min(0, gy)
        if x_hi < x_lo or y_hi < y_lo:
            return None
        x0, y0 = self.rng.randint(x_lo, x_hi), self.rng.randint(y_lo, y_hi)
        # Content moving by +g on screen means the window over the source moves by -g.
        return [src[:, y0 - gy * k // 2: y0 - gy * k // 2 + c, x0 - gx * k // 2: x0 - gx * k // 2 + c] for k in (0, 1, 2)]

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
        c = self.crop
        for _ in range(10):
            text_bg = self.rng.random() < 0.3
            src = self.rng.choice(self.pages) if text_bg else self.rng.choice(frames)
            if text_bg and self.rng.random() < 0.7:                          # scrolling
                g = (0, self._even(self.max_pan))
            elif self.rng.random() < 0.25:                                    # static background
                g = (0, 0)
            else:
                g = (self._even(self.max_pan), self._even(self.max_pan // 2) if self.rng.random() < 0.5 else 0)
            layers = self._layer(src, g)
            if layers is not None:
                break
        else:
            raise RuntimeError("frames too small for synthetic samples")
        out = [l.clone() for l in layers]

        if self.rng.random() < 0.7 or g == (0, 0):                          # a moving object
            oh, ow = self.rng.randint(32, 150), self.rng.randint(32, 150)
            obj_src = self.rng.choice(frames)
            _, H, W = obj_src.shape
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

        if self.rng.random() < 0.4:                                          # static overlay (HUD)
            m = self.rng.choice(self.overlays)
            mask, outline = m[0], m[1]
            col = torch.tensor(self.rng.choice([(1, 1, 1), (1, 0.9, 0.2), (0.3, 1, 0.4), (0.05, 0.05, 0.05)]), dtype=torch.float32,
                               device=self.device).view(3, 1, 1)
            edge = torch.tensor((0, 0, 0) if col.mean() > 0.5 else (1, 1, 1), device=self.device).view(3, 1, 1).float()
            for k in range(3):                                               # identical in all frames
                out[k] = out[k] * (1 - outline) + edge * outline
                out[k] = out[k] * (1 - mask) + col * mask
        return tuple(o.clamp(0, 1) for o in out)

    def batch(self, frames: list[torch.Tensor], n: int):
        samples = [self.sample(frames) for _ in range(n)]
        return [torch.stack([s[j] for s in samples]) for j in range(3)]
