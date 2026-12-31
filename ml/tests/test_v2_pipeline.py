import io
import json
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import torch
import torch.nn as nn
from PIL import Image

from midframe_ml import train
from midframe_ml.export import _WrappedMidpoint
from midframe_ml.losses import (
    edge_aware_flow_smoothness,
    motion_weighted_charbonnier,
    moving_and_tail_metrics,
    multiscale_photometric_loss,
    ternary_census_loss,
)
from midframe_ml.student import MidNetV2, PureANECostVolume, RepConv, build_student, synthesize
from midframe_ml.synthetic import Synth, text_pages


V2_WIDTHS = (8, 16, 24, 32, 40)


class MidNetV2Tests(unittest.TestCase):
    def test_repconv_fuse_matches_unfused(self):
        cases = [
            dict(cin=8, cout=8, stride=1, dilation=1),   # identity skip branch
            dict(cin=8, cout=16, stride=2, dilation=1),  # strided channel change
            dict(cin=8, cout=8, stride=1, dilation=2),   # dilated branch
        ]
        for cfg in cases:
            with self.subTest(**cfg):
                torch.manual_seed(0)
                block = RepConv(**cfg)
                # Populate BatchNorm running stats with non-trivial values before eval/fuse.
                block.train()
                for _ in range(3):
                    _ = block(torch.randn(4, cfg["cin"], 16, 16) * 2.0 + 0.5)
                for m in block.modules():
                    if isinstance(m, nn.BatchNorm2d):
                        with torch.no_grad():
                            m.weight.uniform_(0.5, 1.5)
                            m.bias.uniform_(-0.5, 0.5)
                block.eval()

                x = torch.randn(2, cfg["cin"], 16, 16)
                branches_before = sum(isinstance(m, (nn.Conv2d, nn.BatchNorm2d)) for m in block.modules())
                with torch.no_grad():
                    unfused_out = block(x)

                block.fuse()
                branches_after = sum(isinstance(m, (nn.Conv2d, nn.BatchNorm2d)) for m in block.modules())
                with torch.no_grad():
                    fused_out = block(x)

                torch.testing.assert_close(unfused_out, fused_out, rtol=1e-4, atol=1e-4)
                self.assertLess(branches_after, branches_before)

                # Idempotence check.
                block.fuse()
                branches_refused = sum(isinstance(m, (nn.Conv2d, nn.BatchNorm2d)) for m in block.modules())
                with torch.no_grad():
                    refused_out = block(x)
                self.assertEqual(branches_refused, branches_after)
                torch.testing.assert_close(fused_out, refused_out, rtol=0, atol=0)

    def test_cost_volume_peaks_at_true_shift(self):
        torch.manual_seed(42)
        radius = 2
        diameter = 2 * radius + 1
        cost_vol = PureANECostVolume(radius=radius).eval()

        f0 = torch.randn(1, 16, 14, 14)
        with torch.no_grad():
            zero_cv = cost_vol(f0, f0)
        self.assertEqual(zero_cv.shape, (1, diameter * diameter, 14, 14))
        center_idx = (radius * diameter) + radius
        zero_interior = zero_cv[0, :, 3:-3, 3:-3].mean(dim=(1, 2))
        self.assertEqual(int(zero_interior.argmax().item()), center_idx)

        # Shift f0 by (dx=2, dy=-1): f1(y + dy, x + dx) = f0(y, x).
        dx, dy = 2, -1
        f1 = torch.roll(f0, shifts=(dy, dx), dims=(-2, -1))
        with torch.no_grad():
            cv = cost_vol(f0, f1)
        self.assertEqual(cv.shape, (1, diameter * diameter, 14, 14))
        expected_idx = (dy + radius) * diameter + (dx + radius)
        interior = cv[0, :, 3:-3, 3:-3].mean(dim=(1, 2))
        self.assertEqual(int(interior.argmax().item()), expected_idx)

    def test_midnet_v2_forward_shapes_and_aux(self):
        torch.manual_seed(1)
        net = build_student("v2", widths=V2_WIDTHS, confidence_head=True, midpoint_only=True)
        self.assertIsInstance(net, MidNetV2)
        net.train()
        x0 = torch.rand(2, 3, 64, 96)
        x1 = torch.rand(2, 3, 64, 96)
        # Warm BN stats before switching to eval.
        _ = net(x0, x1)
        net.eval()

        h, w = x0.shape[-2:]
        with torch.no_grad():
            flow, mask = net(x0, x1)
            flow_c, mask_c, conf = net(x0, x1, return_confidence=True)
            flow_a, mask_a, conf_a, aux = net(x0, x1, return_confidence=True, return_aux=True)

        self.assertEqual(flow.shape, (2, 4, h // 4, w // 4))
        self.assertEqual(mask.shape, (2, 1, h // 4, w // 4))
        self.assertEqual(conf.shape, (2, 1, h // 4, w // 4))
        self.assertTrue(((conf > 0) & (conf < 1)).all())
        torch.testing.assert_close(flow, flow_c, rtol=0, atol=0)
        torch.testing.assert_close(mask, mask_c, rtol=0, atol=0)
        torch.testing.assert_close(flow, flow_a, rtol=0, atol=0)
        torch.testing.assert_close(mask, mask_a, rtol=0, atol=0)
        torch.testing.assert_close(conf, conf_a, rtol=0, atol=0)

        self.assertEqual(len(aux), 2)
        expected_scales = [(h // 16, w // 16), (h // 8, w // 8)]
        for item, hw in zip(aux, expected_scales):
            if isinstance(item, tuple):
                af, am = item
                self.assertEqual(af.shape, (2, 4, *hw))
                self.assertEqual(am.shape, (2, 1, *hw))
            else:
                self.assertEqual(item.shape[0], 2)
                self.assertEqual(item.shape[-2:], hw)
                self.assertIn(item.shape[1], (5, 6))

        net.fuse_for_deploy()
        with torch.no_grad():
            flow_f, mask_f, conf_f = net(x0, x1, return_confidence=True)
        torch.testing.assert_close(flow_f, flow, rtol=1e-4, atol=1e-4)
        torch.testing.assert_close(mask_f, mask, rtol=1e-4, atol=1e-4)
        torch.testing.assert_close(conf_f, conf, rtol=1e-4, atol=1e-4)

    def test_midnet_v2_wrapped_midpoint_traces(self):
        torch.manual_seed(2)
        net = build_student("v2", widths=V2_WIDTHS, confidence_head=True, midpoint_only=True).eval()
        net.fuse_for_deploy()
        wrapper = _WrappedMidpoint(net).eval()
        ex = (torch.rand(1, 3, 64, 96), torch.rand(1, 3, 64, 96))
        with torch.no_grad():
            expected = wrapper(*ex)
            traced = torch.jit.trace(wrapper, ex)
            actual = traced(*ex)
        self.assertEqual(expected.shape, (1, 6, 16, 24))
        torch.testing.assert_close(actual, expected, rtol=1e-4, atol=1e-4)


class GameLossesTests(unittest.TestCase):
    def setUp(self):
        torch.manual_seed(3)
        self.img = torch.rand(2, 3, 32, 48) * 0.6 + 0.2
        self.x0 = (self.img + 0.05 * torch.randn_like(self.img)).clamp(0, 1)
        self.x1 = (self.img + 0.05 * torch.randn_like(self.img)).clamp(0, 1)

    def test_identical_inputs_near_zero_and_perturbed_have_gradients(self):
        zero_mwc = motion_weighted_charbonnier(self.img, self.img, self.x0, self.x1)
        zero_census = ternary_census_loss(self.img, self.img)
        zero_smooth = edge_aware_flow_smoothness(torch.zeros(2, 4, 32, 48), self.img)
        zero_aux = [
            (torch.zeros(2, 4, 2, 3), torch.full((2, 1, 2, 3), 0.5)),
            (torch.zeros(2, 4, 4, 6), torch.full((2, 1, 4, 6), 0.5)),
        ]
        zero_ms = multiscale_photometric_loss(zero_aux, self.img, self.img, self.img, synthesize)

        self.assertLess(zero_mwc.item(), 5e-3)
        self.assertLess(zero_census.item(), 1e-4)
        self.assertLess(zero_smooth.item(), 1e-6)
        self.assertLess(zero_ms.item(), 5e-3)

        pred = (self.img + 0.1 * torch.randn_like(self.img)).clamp(0, 1).detach().requires_grad_(True)
        for name, fn in (
            ("motion_weighted_charbonnier", lambda p: motion_weighted_charbonnier(p, self.img, self.x0, self.x1)),
            ("ternary_census_loss", lambda p: ternary_census_loss(p, self.img)),
        ):
            with self.subTest(loss=name):
                val = fn(pred)
                self.assertTrue(torch.isfinite(val))
                self.assertGreater(val.item(), 0.0)
                grad = torch.autograd.grad(val, pred)[0]
                self.assertTrue(torch.isfinite(grad).all())
                self.assertGreater(grad.abs().sum().item(), 0.0)

        aux_flow = torch.randn(2, 4, 4, 6, requires_grad=True)
        aux_mask = torch.full((2, 1, 4, 6), 0.5, requires_grad=True)
        ms_val = multiscale_photometric_loss([(aux_flow, aux_mask)], self.x0, self.x1, self.img, synthesize)
        self.assertTrue(torch.isfinite(ms_val))
        self.assertGreater(ms_val.item(), 0.0)
        ms_grads = torch.autograd.grad(ms_val, (aux_flow, aux_mask))
        self.assertTrue(all(torch.isfinite(g).all() for g in ms_grads))
        self.assertGreater(sum(g.abs().sum().item() for g in ms_grads), 0.0)

        flow = torch.randn(2, 4, 32, 48, requires_grad=True)
        smooth_val = edge_aware_flow_smoothness(flow, self.img)
        self.assertTrue(torch.isfinite(smooth_val))
        self.assertGreater(smooth_val.item(), 0.0)
        smooth_grad = torch.autograd.grad(smooth_val, flow)[0]
        self.assertTrue(torch.isfinite(smooth_grad).all())
        self.assertGreater(smooth_grad.abs().sum().item(), 0.0)

    def test_ternary_census_illumination_invariance(self):
        base = torch.rand(1, 3, 32, 32) * 0.4 + 0.3
        scaled = base * 0.55
        shifted = torch.roll(base, shifts=(3, 4), dims=(-2, -1))
        loss_scaled = ternary_census_loss(scaled, base)
        loss_shifted = ternary_census_loss(shifted, base)
        self.assertLess(loss_scaled.item(), loss_shifted.item() * 0.25)

    def test_edge_aware_smoothness_lower_across_strong_edge(self):
        flow = torch.zeros(1, 4, 32, 32)
        flow[:, :, :, 16:] = 4.0
        flat_img = torch.full((1, 3, 32, 32), 0.5)
        edge_img = torch.zeros(1, 3, 32, 32)
        edge_img[:, :, :, 16:] = 1.0
        loss_flat = edge_aware_flow_smoothness(flow, flat_img)
        loss_edge = edge_aware_flow_smoothness(flow, edge_img)
        self.assertLess(loss_edge.item(), loss_flat.item())

    def test_moving_and_tail_metrics_keys(self):
        pred = (self.img + 0.03 * torch.randn_like(self.img)).clamp(0, 1)
        metrics = moving_and_tail_metrics(pred, self.img, self.x0, self.x1)
        for key in ("psnr", "moving_psnr", "worst5_psnr"):
            self.assertIn(key, metrics)
            self.assertTrue(torch.isfinite(torch.tensor(metrics[key])).item())


class TrainV2SmokeTests(unittest.TestCase):
    def test_two_step_midpoint_only_no_teacher_smoke(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "frames").mkdir()
            rows = []
            for split_idx, split in enumerate(("train", "train", "val")):
                frames = []
                for j in range(3):
                    rel = f"frames/{split_idx}_{j}.jpg"
                    color = ((split_idx * 40 + j * 50) % 255, (j * 70) % 255, 80)
                    Image.new("RGB", (64, 32), color).save(root / rel)
                    frames.append(rel)
                rows.append(
                    dict(
                        video="v2smoke",
                        content="game",
                        split=split,
                        fps=60,
                        frames=frames,
                        a=frames[0],
                        b=frames[1],
                        c=frames[2],
                        gap=1,
                        t=0.5,
                    )
                )
            (root / "manifest.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))

            run = root / "run"
            args = [
                "train",
                "--data", str(root),
                "--run", str(run),
                "--device", "cpu",
                "--steps", "2",
                "--batch", "1",
                "--arch", "v2",
                "--midpoint-only",
                "--teacher-weight", "0",
                "--game-losses",
                "--confidence-head",
                "--crop-w", "64",
                "--crop-h", "32",
                "--grad-accum", "2",
                "--widths", ",".join(map(str, V2_WIDTHS)),
                "--teacher", str(root / "missing_rife.pkl"),
            ]
            # Deliberately do not mock RIFETeacher: passing a nonexistent path ensures it is not loaded.
            with patch("sys.argv", args), redirect_stdout(io.StringIO()):
                train.main()

            ckpt = torch.load(run / "last.pt", map_location="cpu", weights_only=True)
            self.assertEqual(ckpt["arch"], "v2")
            self.assertTrue(ckpt["midpoint_only"])
            self.assertTrue(ckpt["confidence_head"])
            self.assertEqual(ckpt["step"], 2)


class RectangularSynthTests(unittest.TestCase):
    def test_rect_synth_output_shapes_and_range(self):
        pages = text_pages(2, 160, 160)
        with patch("midframe_ml.synthetic.text_pages", return_value=pages):
            synth = Synth("cpu", crop=(32, 64), max_pan=8, seed=7)
        y, x = torch.meshgrid(torch.linspace(0.15, 0.65, 160), torch.linspace(0.2, 0.7, 160), indexing="ij")
        scene = torch.stack((x, y, torch.full_like(x, 0.65)))
        batches = synth.batch([scene], 4)
        self.assertEqual(len(batches), 3)
        for batch in batches:
            self.assertEqual(batch.shape, (4, 3, 32, 64))
            for sample in batch:
                self.assertEqual(sample.shape, (3, 32, 64))
                self.assertTrue(torch.isfinite(sample).all())
                self.assertTrue(((sample >= 0) & (sample <= 1)).all())


if __name__ == "__main__":
    unittest.main()
