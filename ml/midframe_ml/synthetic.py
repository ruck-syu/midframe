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


def _hud_overlays(n: int, width: int, height: int, seed: int) -> list[np.ndarray]:
    """Translucent screen-space HUDs with a health bar, minimap and text panel."""
    from PIL import Image, ImageDraw

    def px(coords):
        extents = (width - 1, height - 1) * (len(coords) // 2)
        return tuple(round(value * extent) for value, extent in zip(coords, extents))

    rng = random.Random(seed)
    font = _font(max(6, height // 22))
    overlays = []
    for _ in range(n):
        img = Image.new("RGBA", (width, height))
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

    def __init__(self, device, crop: int | tuple[int, int] = 256, max_pan: int = 48, max_obj: int = 60, seed: int = 0):
        self.device, self.max_pan, self.max_obj = device, max_pan, max_obj
        self.crop_h, self.crop_w = (crop, crop) if isinstance(crop, int) else crop
        self.crop = max(self.crop_h, self.crop_w)
        self.rng = random.Random(seed)
        width = max(960, self.crop_w + 2 * max_pan + 8)
        height = max(1200, self.crop_h + 2 * max_pan + 8)
        self.pages = [torch.from_numpy(p).permute(2, 0, 1).to(device).float() / 255
                      for p in text_pages(12, width, height, seed)]
        self.overlays = [torch.from_numpy(m).to(device).float() / 255
                         for m in overlay_masks(48, self.crop_w, self.crop_h, seed + 1)]
        self.huds = [torch.from_numpy(m).permute(2, 0, 1).to(device)
                     for m in _hud_overlays(12, self.crop_w, self.crop_h, seed + 2)]

    def _even(self, m: int) -> int:
        return 2 * self.rng.randint(-m, m)

    def _layer(self, src: torch.Tensor, g: tuple[int, int], size: int | tuple[int, int] | None = None):
        """A crop of `src` at three times as it pans by g (total over a→c); None if src is too small."""
        if size is None:
            size = (self.crop_h, self.crop_w)
        crop_h, crop_w = (size, size) if isinstance(size, int) else size
        _, h, w = src.shape
        gx, gy = g
        # the window moves from x0 to x0 - gx; both must fit
        x_lo, x_hi = max(0, gx), w - crop_w + min(0, gx)
        y_lo, y_hi = max(0, gy), h - crop_h + min(0, gy)
        if x_hi < x_lo or y_hi < y_lo:
            return None
        x0, y0 = self.rng.randint(x_lo, x_hi), self.rng.randint(y_lo, y_hi)
        # Content moving by +g on screen means the window over the source moves by -g.
        layers = []
        for k in (0, 1, 2):
            x, y = x0 - gx * k // 2, y0 - gy * k // 2
            layers.append(src[:, y:y + crop_h, x:x + crop_w])
        return layers

    def _coordinates(self, size: tuple[int, int], src: torch.Tensor):
        axes = [(torch.arange(n, device=src.device, dtype=src.dtype) + 0.5) * (2 / n) - 1 for n in size]
        return torch.meshgrid(*axes, indexing="ij")

    def _squash(self, layers, scale: tuple[float, float]):
        if scale == (1.0, 1.0):
            return layers
        yy, xx = self._coordinates((self.crop_h, self.crop_w), layers[0])
        sx, sy = scale
        h, w = layers[0].shape[-2:]
        grid = torch.stack((xx * (self.crop_w / w / sx), yy * (self.crop_h / h / sy)), dim=-1)
        return F.grid_sample(torch.stack(layers), grid.expand(len(layers), -1, -1, -1), align_corners=False)

    def _camera_layer(self, src: torch.Tensor, size: int | tuple[int, int], t: float = 0.5):
        """Render zoom, rotation, shear and perspective directly at each time."""
        return self._render_camera_layer(src, size, t, wide=False)

    def _render_camera_layer(self, src: torch.Tensor, size: int | tuple[int, int], t: float, *, wide: bool):
        crop_h, crop_w = (size, size) if isinstance(size, int) else size
        zoom_bounds, degrees, max_shear, max_perspective = (
            ((0.90, 1.10), 8, 0.09, 0.06) if wide else ((0.94, 1.06), 4, 0.06, 0.035)
        )
        # Include cross-axis rotation in the margin for crops with a large aspect ratio.
        excursion = math.sin(math.radians(degrees) * max(abs(t), abs(1 - t))) / 2
        margin_x = math.ceil(max(crop_w * 0.25, crop_w * 0.1 + crop_h * (excursion + max_shear / 2))) + 2
        margin_y = math.ceil(max(crop_h * 0.25, crop_h * 0.1 + crop_w * excursion)) + 2
        canvas_w, canvas_h = crop_w + 2 * margin_x, crop_h + 2 * margin_y
        _, h, w = src.shape
        if h < canvas_h or w < canvas_w:
            return None
        x0, y0 = self.rng.randint(0, w - canvas_w), self.rng.randint(0, h - canvas_h)
        canvas = src[:, y0:y0 + canvas_h, x0:x0 + canvas_w]
        zoom = self.rng.uniform(*zoom_bounds)
        rotation = math.radians(self.rng.uniform(-degrees, degrees))
        shear = self.rng.uniform(-max_shear, max_shear)
        perspective_x, perspective_y = (self.rng.uniform(-max_perspective, max_perspective) for _ in range(2))
        # Shift all three grids by the same fraction of a canvas pixel so the midpoint is filtered too.
        offset_x = self.rng.uniform(-0.25, 0.25) * (2 / canvas_w)
        offset_y = self.rng.uniform(-0.25, 0.25) * (2 / canvas_h)

        yy, xx = self._coordinates((crop_h, crop_w), src)
        aspect = crop_w / crop_h
        grids = []
        for phase in (-t, 0.0, 1 - t):
            cos, sin = math.cos(rotation * phase), math.sin(rotation * phase)
            perspective = 1 + phase * (perspective_x * xx + perspective_y * yy)
            scale = zoom ** phase * perspective
            x = (cos * xx + (shear * phase - sin) * yy / aspect) * ((crop_w / canvas_w) / scale)
            y = (sin * xx * aspect + cos * yy) * ((crop_h / canvas_h) / scale)
            grids.append(torch.stack((x + offset_x, y + offset_y), dim=-1))
        before, midpoint, after = F.grid_sample(canvas.expand(3, -1, -1, -1), torch.stack(grids),
                                                mode="bilinear", align_corners=False)
        return before, midpoint, after

    def _border_pan(self, src: torch.Tensor, size: int | tuple[int, int], vertical: bool):
        crop_h, crop_w = (size, size) if isinstance(size, int) else size
        _, h, w = src.shape
        # Even, one-axis shifts shorter than the visible crop keep every target pixel
        # visible in at least one endpoint, including after anisotropic scaling.
        space = h - crop_h if vertical else w - crop_w
        visible = self.crop_h if vertical else self.crop_w
        limit = min(4 * self.max_pan, visible * 3 // 4, space) // 2
        if limit < 1 or h < crop_h or w < crop_w:
            return None
        distance = 2 * self.rng.randint(min(self.max_pan + 1, limit), limit)
        shift = self.rng.choice((-distance, distance))
        return (0, shift) if vertical else (shift, 0)

    def _apply_hud(self, layers, margin: int | tuple[int, int]):
        kind = self.rng.random()
        if kind >= 0.65:
            return
        margin_y, margin_x = (margin, margin) if isinstance(margin, int) else margin
        rows, cols = slice(margin_y, margin_y + self.crop_h), slice(margin_x, margin_x + self.crop_w)
        if kind < 0.4:
            mask, outline = self.rng.choice(self.overlays)
            color = self.rng.choice([(1, 1, 1), (1, 0.9, 0.2), (0.3, 1, 0.4), (0.05, 0.05, 0.05)])
            col = torch.tensor(color, dtype=torch.float32, device=self.device).view(3, 1, 1)
            edge = 0.0 if sum(color) > 1.5 else 1.0
            for layer in layers:
                view = layer[:, rows, cols]
                view.copy_((view * (1 - outline) + edge * outline) * (1 - mask) + col * mask)
        else:
            hud = self.rng.choice(self.huds).float() / 255
            for layer in layers:
                layer[:, rows, cols].lerp_(hud[:3], hud[3:])

    def _shape(self, h: int, w: int) -> torch.Tensor:
        kind = self.rng.random()
        if kind < 0.3:
            return torch.ones(h, w, device=self.device)
        yy, xx = torch.meshgrid(torch.linspace(-1, 1, h, device=self.device), torch.linspace(-1, 1, w, device=self.device),
                                indexing="ij")
        if kind < 0.55:
            return ((xx ** 2 + yy ** 2) <= 1).float()
        if kind < 0.75:
            r = 0.6
            corners = (xx.abs() - (1 - r)).clamp(min=0).square() + (yy.abs() - (1 - r)).clamp(min=0).square()
            return (corners <= r * r).float()

        def limb(x0, y0, x1, y1, radius):
            dx, dy = x1 - x0, y1 - y0
            u = (((xx - x0) * dx + (yy - y0) * dy) / (dx * dx + dy * dy)).clamp(0, 1)
            return ((xx - x0 - u * dx).square() + (yy - y0 - u * dy).square()) <= radius * radius

        stride = self.rng.uniform(0.22, 0.58)
        head = (xx / 0.23).square() + ((yy + 0.71) / 0.23).square() <= 1
        torso = (xx / 0.37).square() + ((yy + 0.10) / 0.53).square() <= 1
        arms = limb(-0.24, -0.42, -0.65, 0.14, 0.13) | limb(0.24, -0.42, 0.71, -0.10, 0.13)
        legs = limb(-0.17, 0.21, -stride, 0.83, 0.16) | limb(0.17, 0.21, 0.68 - stride, 0.77, 0.16)
        silhouette = head | torso | arms | legs
        return (silhouette.flip((1,)) if self.rng.random() < 0.5 else silhouette).float()

    def _apply_object(self, layers, frames):
        crop_h, crop_w = layers[0].shape[-2:]
        obj_src = self.rng.choice(frames)
        _, h, w = obj_src.shape
        oh, ow = self.rng.randint(min(32, h), min(150, h)), self.rng.randint(min(32, w), min(150, w))
        y, x = self.rng.randint(0, h - oh), self.rng.randint(0, w - ow)
        patch = obj_src[:, y:y + oh, x:x + ow]
        if self.rng.random() < 0.3:
            patch = patch * self.rng.uniform(0.4, 1.4)
        alpha = self._shape(oh, ow)
        vx, vy = self._even(self.max_obj), self._even(self.max_obj)
        px = self.rng.randint(-ow // 2, crop_w - ow // 2)
        py = self.rng.randint(-oh // 2, crop_h - oh // 2)
        for k, layer in enumerate(layers):
            ox, oy = px + vx * k // 2, py + vy * k // 2
            x0, y0, x1, y1 = max(0, ox), max(0, oy), min(crop_w, ox + ow), min(crop_h, oy + oh)
            if x1 <= x0 or y1 <= y0:
                continue
            a = alpha[y0 - oy:y1 - oy, x0 - ox:x1 - ox]
            p = patch[:, y0 - oy:y1 - oy, x0 - ox:x1 - ox].clamp(0, 1)
            layer[:, y0:y1, x0:x1].lerp_(p, a)

    def _lighting(self, layers):
        phases = (0.0, 0.5, 1.0)
        if self.rng.random() < 0.5:
            slope = self.rng.uniform(-0.08, 0.08)
            return [layer * (1 + slope * (phase - 0.5)) for layer, phase in zip(layers, phases)]

        h, w = layers[0].shape[-2:]
        yy, xx = self._coordinates((h, w), layers[0])
        x, y = self.rng.uniform(-0.7, 0.7), self.rng.uniform(-0.7, 0.7)
        size = min(h, w)
        distance = ((xx - x) * (w / size)).square() + ((yy - y) * (h / size)).square()
        radius = self.rng.uniform(0.15, 0.45)
        strength, peak = self.rng.uniform(0.06, 0.25), self.rng.uniform(0, 1)
        bloom = torch.exp(-distance / (2 * radius ** 2)) * strength
        return [layer + bloom * math.exp(-((phase - peak) / 0.5) ** 2) for layer, phase in zip(layers, phases)]

    @staticmethod
    def _subsample_chroma(layers):
        # BT.709 NV12 uses full-resolution luma and one chroma sample per 2x2 block.
        rgb = torch.stack(tuple(layers))
        r, g, b = rgb.unbind(dim=1)
        luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        chroma = torch.stack((r - luma, b - luma), dim=1)
        reduced = F.avg_pool2d(chroma, kernel_size=2, stride=2, ceil_mode=True)
        h, w = luma.shape[-2:]
        red, blue = F.interpolate(reduced, scale_factor=2, mode="bilinear", align_corners=False)[..., :h, :w].unbind(1)
        green = -(0.2126 * red + 0.0722 * blue) / 0.7152
        return luma.unsqueeze(1) + torch.stack((red, green, blue), dim=1)

    def sample(self, frames: list[torch.Tensor]):
        """Render a, b, c (3, crop_h, crop_w) from full (3,H,W) float images in [0,1]."""
        scale = (self.rng.uniform(0.90, 1.10), self.rng.uniform(0.90, 1.10)) if self.rng.random() < 0.4 else (1.0, 1.0)
        padding = (1 / min(1.0, *scale) - 1) / 2
        margin_y, margin_x = math.ceil(self.crop_h * padding), math.ceil(self.crop_w * padding)
        canvas = self.crop_h + 2 * margin_y, self.crop_w + 2 * margin_x
        for _ in range(10):
            text_bg = self.rng.random() < 0.3
            src = self.rng.choice(self.pages) if text_bg else self.rng.choice(frames)
            motion = self.rng.random()
            border_pan = 0.2 <= motion < 0.4 and self.max_pan > 0
            if motion < 0.2:
                layers = (self._camera_layer(src, canvas) if motion < 0.1
                          else self._render_camera_layer(src, canvas, 0.5, wide=True))
                static = False
            else:
                if border_pan:
                    g = self._border_pan(src, canvas, vertical=text_bg or self.rng.random() < 0.25)
                elif text_bg and self.rng.random() < 0.7:
                    g = (0, self._even(self.max_pan))
                elif self.rng.random() < 0.25:
                    g = (0, 0)
                else:
                    g = (self._even(self.max_pan), self._even(self.max_pan // 2) if self.rng.random() < 0.5 else 0)
                layers = self._layer(src, g, canvas) if g is not None else None
                static = g == (0, 0)
            if layers is not None:
                break
        else:
            raise RuntimeError("frames too small for synthetic samples")
        # Leave the entering and leaving strips clear of objects and HUD on border pans.
        if not border_pan:
            layers = [layer.clone() for layer in layers]
            if self.rng.random() < 0.7 or static:
                self._apply_object(layers, frames)
        if self.rng.random() < 0.2:
            layers = self._lighting(layers)
        if not border_pan:
            self._apply_hud(layers, (margin_y, margin_x))
        layers = [layer.clamp(0, 1) for layer in self._squash(layers, scale)]
        if self.rng.random() < 0.25:
            return tuple(layer.clamp(0, 1) for layer in self._subsample_chroma(layers))
        return tuple(layers)

    def batch(self, frames: list[torch.Tensor], n: int):
        samples = [self.sample(frames) for _ in range(n)]
        return [torch.stack([s[j] for s in samples]) for j in range(3)]
