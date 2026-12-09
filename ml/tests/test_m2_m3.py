import io
import json
import math
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import Mock, patch

import torch
from PIL import Image

from midframe_ml import train
from midframe_ml.export import _Wrapped
from midframe_ml.student import MidNet
from midframe_ml.synthetic import Synth, text_pages


WIDTHS = (4, 8, 8, 8, 8)


class MidNetTests(unittest.TestCase):
    def setUp(self):
        self.inputs = (torch.rand(1, 3, 32, 64), torch.rand(1, 3, 32, 64), torch.full((1, 1, 1, 1), 0.5))

    def test_default_five_channel_forward(self):
        net = MidNet(WIDTHS)
        self.assertEqual(net.head.out_channels, 5)
        with torch.no_grad():
            flow, mask = net(*self.inputs)
            extra_flow, extra_mask, confidence = net(*self.inputs, return_confidence=True)
        self.assertEqual(flow.shape, (1, 4, 8, 16))
        self.assertEqual(mask.shape, (1, 1, 8, 16))
        self.assertTrue(torch.equal(flow, extra_flow))
        self.assertTrue(torch.equal(mask, extra_mask))
        self.assertIsNone(confidence)

    def test_six_channel_forward(self):
        net = MidNet(WIDTHS, confidence_head=True)
        self.assertEqual(net.head.out_channels, 6)
        with torch.no_grad():
            flow, mask, conf = net(*self.inputs, return_confidence=True)
            default_flow, default_mask = net(*self.inputs)
        self.assertEqual(flow.shape, (1, 4, 8, 16))
        self.assertEqual(mask.shape, (1, 1, 8, 16))
        self.assertEqual(conf.shape, mask.shape)
        self.assertTrue(((conf > 0) & (conf < 1)).all())
        self.assertTrue(torch.equal(default_flow, flow))
        self.assertTrue(torch.equal(default_mask, mask))

    def test_legacy_checkpoint_upgrade(self):
        legacy = MidNet(WIDTHS)
        with torch.no_grad():
            legacy.head.weight.normal_()
            legacy.head.bias.normal_()
        state = legacy.state_dict()
        new = MidNet(WIDTHS, confidence_head=True)
        with torch.no_grad():
            new.head.weight[5].fill_(1)
            new.head.bias[5].fill_(-2)
        new.load_compatible_state_dict(state)

        for name, value in state.items():
            with self.subTest(name=name):
                loaded = new.state_dict()[name]
                self.assertTrue(torch.equal(loaded[:5] if name.startswith("head.") else loaded, value))
        self.assertEqual(state["head.weight"].shape[0], 5)
        self.assertEqual(state["head.bias"].shape[0], 5)
        self.assertEqual(new.head.weight[5].count_nonzero().item(), 0)
        self.assertEqual(new.head.bias[5].item(), 2.0)
        with torch.no_grad():
            _, _, conf = new(*self.inputs, return_confidence=True)
        torch.testing.assert_close(conf, torch.full_like(conf, 1 / (1 + math.exp(-2))))

    def test_matching_checkpoint_preserves_all_channels(self):
        for enabled in (False, True):
            with self.subTest(confidence_head=enabled):
                original = MidNet(WIDTHS, confidence_head=enabled)
                with torch.no_grad():
                    original.head.weight.normal_()
                    original.head.bias.normal_()
                new = MidNet(WIDTHS, confidence_head=enabled)
                new.load_compatible_state_dict(original.state_dict())
                for name, value in original.state_dict().items():
                    self.assertTrue(torch.equal(new.state_dict()[name], value), name)

    def test_wrapped_outputs_trace_with_both_head_sizes(self):
        for enabled in (False, True):
            with self.subTest(confidence_head=enabled), torch.no_grad():
                net = MidNet(WIDTHS, confidence_head=enabled).eval()
                wrapper = _Wrapped(net).eval()
                flow, mask, conf = net(*self.inputs, return_confidence=True)
                expected = torch.cat((flow, mask, conf) if enabled else (flow, mask), dim=1)
                output = wrapper(*self.inputs)
                self.assertEqual(output.shape, (1, 6 if enabled else 5, 8, 16))
                torch.testing.assert_close(output, expected)
                torch.testing.assert_close(torch.jit.trace(wrapper, self.inputs)(*self.inputs), expected)


class TrainingConfidenceTests(unittest.TestCase):
    @staticmethod
    def _run_from_checkpoint(checkpoint, *, resume, extra_args=()):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            run = root / "run"
            run.mkdir()
            path = run / "last.pt" if resume else root / "init.pt"
            torch.save(checkpoint, path)
            # Use the time budget to save the restored state before the first optimizer step.
            args = ["train", "--run", str(run), "--device", "cpu", "--steps", "100000", "--batch", "1",
                    "--widths", ",".join(map(str, WIDTHS)), "--hours", "1e-12", *extra_args]
            if not resume:
                args.extend(("--init", str(path)))
            with (patch("sys.argv", args), patch.object(train, "Triplets", return_value=[None]),
                  patch.object(train, "RIFETeacher"), redirect_stdout(io.StringIO())):
                train.main()
            return torch.load(run / "last.pt", map_location="cpu", weights_only=True)

    def test_six_channel_checkpoint_auto_detected_on_resume_and_init(self):
        original = MidNet(WIDTHS, confidence_head=True)
        with torch.no_grad():
            original.head.weight[5].normal_()
            original.head.bias[5].fill_(-1)
        state = original.state_dict()
        for resume in (True, False):
            for metadata in ({}, {"confidence_head": True}):
                with self.subTest(resume=resume, metadata=metadata):
                    loaded = self._run_from_checkpoint({"student": state, "step": 9, **metadata}, resume=resume)
                    self.assertTrue(loaded["confidence_head"])
                    self.assertEqual(loaded["step"], 9 if resume else 0)
                    for name, value in state.items():
                        torch.testing.assert_close(loaded["student"][name], value, rtol=0, atol=0)

    def test_confidence_target_has_noise_floor_and_saturates(self):
        err = torch.tensor([0.0, 0.01, 0.015, 0.0825, 0.15, 1.0])
        target = train._confidence_target(err)
        torch.testing.assert_close(target[:3], torch.ones(3), rtol=0, atol=0)
        torch.testing.assert_close(target[3], torch.tensor(0.5))
        torch.testing.assert_close(target[4:], torch.zeros(2), rtol=0, atol=0)

    def test_legacy_adamw_upgrade_seeds_confidence_second_moment(self):
        student = MidNet(WIDTHS)
        opt = torch.optim.AdamW(student.parameters())
        sched = torch.optim.lr_scheduler.LambdaLR(opt, lambda _: 1.0)
        for param in (student.head.weight, student.head.bias):
            values = torch.linspace(0.1, 0.5, param.numel()).reshape_as(param)
            opt.state[param] = {"step": torch.tensor(20000.0), "exp_avg": values, "exp_avg_sq": values.square()}
        checkpoint = {"student": student.state_dict(), "step": 20000, "opt": opt.state_dict(),
                      "sched": sched.state_dict(), "scaler": {}}
        loaded = self._run_from_checkpoint(checkpoint, resume=True, extra_args=("--confidence-head",))
        self.assertTrue(loaded["confidence_head"])
        self.assertEqual(loaded["opt"]["state"].keys(), checkpoint["opt"]["state"].keys())
        for param, old in checkpoint["opt"]["state"].items():
            with self.subTest(param=param):
                new = loaded["opt"]["state"][param]
                self.assertEqual(new["step"].item(), old["step"].item())
                for name in ("exp_avg", "exp_avg_sq"):
                    torch.testing.assert_close(new[name][:5], old[name], rtol=0, atol=0)
                torch.testing.assert_close(new["exp_avg"][5], torch.zeros_like(old["exp_avg"][0]), rtol=0, atol=0)
                torch.testing.assert_close(new["exp_avg_sq"][5], old["exp_avg_sq"].mean(dim=0), rtol=0, atol=0)
                self.assertTrue((new["exp_avg_sq"][5] > 0).all())


class TrainingDataTests(unittest.TestCase):
    @staticmethod
    def _teacher(a, c, t):
        mask = (1 - t).expand_as(a[:, :1])
        flow = torch.cat((a[:, :2] - c[:, :2], c[:, :2] - a[:, :2]), dim=1)
        return flow, mask, a * mask + c * (1 - mask)

    def test_masked_teacher_preserves_full_batch_losses_and_gradients(self):
        t = torch.tensor([0.25, 0.5, 0.75, 0.5]).view(4, 1, 1, 1)
        x0 = t.expand(4, 3, 16, 16)
        xm, x1 = x0 * 0.5, 1 - x0
        full_flow, full_mask, full_image = self._teacher(x0, x1, t)
        flow_up = (full_flow + t).requires_grad_()
        mask_up = (full_mask - t * 0.5).requires_grad_()
        out = flow_up[:, :3] * mask_up
        distill = 0.5

        for synthetic in ([False, True, False, True], [True] * 4, [False] * 4):
            with self.subTest(synthetic=synthetic):
                is_syn = torch.tensor(synthetic)
                real = torch.tensor([False, False, True, False]) | is_syn
                teacher_rows = (~is_syn).nonzero(as_tuple=True)[0] if any(synthetic) else slice(None)
                teacher = Mock(side_effect=self._teacher)
                target, fields = train._teacher_targets(teacher, x0, xm, x1, t, real, teacher_rows,
                                                        amp=False, amp_dtype=torch.float16)
                if all(synthetic):
                    teacher.assert_not_called()
                else:
                    teacher.assert_called_once()
                    for actual, values in zip(teacher.call_args.args, (x0, x1, t)):
                        torch.testing.assert_close(actual, values[~is_syn], rtol=0, atol=0)

                expected_target = torch.where(real.view(4, 1, 1, 1), xm, full_image)
                torch.testing.assert_close(target, expected_target, rtol=0, atol=0)
                actual_losses = train._teacher_matching_losses(fields, flow_up, mask_up, teacher_rows, distill)
                keep = (~is_syn).float()
                expected_losses = [
                    ((pred - truth).abs().mean((1, 2, 3)) * keep).sum() / keep.sum().clamp(min=1) * 0.01 * distill
                    for pred, truth in ((flow_up, full_flow), (mask_up, full_mask))
                ]
                for actual, expected in zip(actual_losses, expected_losses):
                    torch.testing.assert_close(actual, expected, rtol=0, atol=0)
                actual = train.charbonnier(out, target) + 0.5 * train.laplacian_loss(out, target) + sum(actual_losses)
                expected = (train.charbonnier(out, expected_target)
                            + 0.5 * train.laplacian_loss(out, expected_target) + sum(expected_losses))
                torch.testing.assert_close(actual, expected, rtol=0, atol=0)
                actual_grads = torch.autograd.grad(actual, (flow_up, mask_up), retain_graph=True)
                expected_grads = torch.autograd.grad(expected, (flow_up, mask_up), retain_graph=True)
                for actual_grad, expected_grad in zip(actual_grads, expected_grads):
                    torch.testing.assert_close(actual_grad, expected_grad, rtol=0, atol=0)

    def test_cli_trains_from_recorder_manifest(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "train").mkdir()
            rows = []
            for i, split in enumerate(("train", "val")):
                frames = [f"train/{j:06d}.jpg" for j in range(i * 3 + 1, i * 3 + 4)]
                for j, frame in enumerate(frames):
                    Image.new("RGB", (32, 32), (j * 60, 0, 0)).save(root / frame)
                rows.append(dict(video="recording", content="games", split=split, fps=60, frames=frames,
                                 a=frames[0], b=frames[1], c=frames[2], gap=1, t=0.375))
            (root / "train_manifest.jsonl").write_text("".join(json.dumps(row) + "\n" for row in rows))
            (root / "manifest.jsonl").write_text(json.dumps(dict(rows[1], content="game")) + "\n")
            self.assertEqual(train.Triplets(root, "val", {"games"})[0][1], 0.375)

            run = root / "run"
            args = ["train", "--data", str(root), "--manifest", "train_manifest.jsonl", "--contents", "game",
                    "--run", str(run), "--device", "cpu", "--steps", "1", "--batch", "1", "--crop", "32",
                    "--widths", ",".join(map(str, WIDTHS))]
            teacher = Mock(side_effect=self._teacher)
            teacher.to.return_value = teacher
            with (patch("sys.argv", args), patch.object(train, "RIFETeacher", return_value=teacher),
                  redirect_stdout(io.StringIO())):
                train.main()
            checkpoint = torch.load(run / "last.pt", map_location="cpu", weights_only=True)
            self.assertEqual(checkpoint["step"], 1)
            self.assertEqual(teacher.call_count, 2)
            self.assertEqual(teacher.call_args.args[2].item(), 0.375)


class SyntheticTests(unittest.TestCase):
    def setUp(self):
        pages = text_pages(2, 160, 160)
        with patch("midframe_ml.synthetic.text_pages", return_value=pages):
            self.synth = Synth("cpu", crop=64, max_pan=12, seed=7)

    @staticmethod
    def _scene(side):
        y, x = torch.meshgrid(torch.linspace(0.15, 0.65, side), torch.linspace(0.2, 0.7, side), indexing="ij")
        return torch.stack((x, y, torch.full_like(x, 0.65)))

    def assertValidTriplet(self, layers):
        self.assertEqual(len(layers), 3)
        for layer in layers:
            self.assertEqual(layer.shape, (3, 64, 64))
            self.assertTrue(torch.isfinite(layer).all())
            self.assertTrue(((layer >= 0) & (layer <= 1)).all())

    def test_anisotropic_squash_applies_same_xy_transform_to_all_times(self):
        scene = self._scene(72)
        layers = [scene + offset for offset in (0, 0.1, 0.2)]
        sx, sy = 0.90, 1.10
        squashed = self.synth._squash(layers, (sx, sy))
        self.assertValidTriplet(squashed)
        for output, original in zip(squashed, layers):
            x_step = output[0, 32, 33] - output[0, 32, 32]
            y_step = output[1, 33, 32] - output[1, 32, 32]
            self.assertAlmostEqual(x_step.item(), 0.5 / (71 * sx), places=6)
            self.assertAlmostEqual(y_step.item(), 0.5 / (71 * sy), places=6)
            torch.testing.assert_close(output[:, 31:33, 31:33].mean((1, 2)), original.mean((1, 2)))

    def test_translucent_hud_blends_same_graphics_over_each_time(self):
        scene = self._scene(64)
        originals = [scene.roll(shift, dims=2) for shift in (0, 12, 24)]
        layers = [layer.clone() for layer in originals]
        hud = self.synth.huds[0]
        with patch.object(self.synth.rng, "random", return_value=0.5), patch.object(self.synth.rng, "choice", return_value=hud):
            self.synth._apply_hud(layers, margin=0)
        self.assertValidTriplet(layers)
        rgb, alpha = (hud[:3].float() / 255, hud[3:].float() / 255)
        active = alpha[alpha > 0]
        self.assertTrue(((active >= 0.3) & (active <= 0.8)).all())
        for y, x in ((6, 8), (8, 50), (52, 8)):
            self.assertGreater(alpha[0, y, x].item(), 0)
        for original, result in zip(originals, layers):
            torch.testing.assert_close(result, original * (1 - alpha) + rgb * alpha)

    def test_camera_filters_midpoint_and_uses_real_border_texture(self):
        scene = self._scene(100)
        scene[0, :, 1::2] = 1
        with patch.object(self.synth.rng, "uniform", side_effect=(0.94, 4.0, 0.06, -0.035, -0.035, 0.25, -0.125)):
            before, midpoint, after = self.synth._camera_layer(scene, size=64, t=0.25)
        self.assertValidTriplet((before, midpoint, after))
        center = 0.75 * scene[:, 18:82, 18:82] + 0.25 * scene[:, 18:82, 19:83]
        above = 0.75 * scene[:, 17:81, 18:82] + 0.25 * scene[:, 17:81, 19:83]
        torch.testing.assert_close(midpoint, 0.875 * center + 0.125 * above, rtol=0, atol=1e-5)
        for endpoint in (before, after):
            self.assertGreater((endpoint - midpoint).abs().max().item(), 0.002)
            torch.testing.assert_close(endpoint[2], torch.full_like(endpoint[2], 0.65))

    def test_border_pan_midpoint_texture_is_visible_in_at_least_one_endpoint(self):
        scene = self._scene(144)
        for vertical in (False, True):
            with self.subTest(vertical=vertical):
                shift = self.synth._border_pan(scene, 64, vertical=vertical)
                distance = shift[1] if vertical else shift[0]
                self.assertGreater(abs(distance), 2 * self.synth.max_pan)
                layers = self.synth._layer(scene, shift, 64)
                self.assertValidTriplet(layers)
                before, midpoint, after = layers if distance > 0 else layers[::-1]
                if vertical:
                    before, midpoint, after = (layer.transpose(1, 2) for layer in (before, midpoint, after))
                half = abs(distance) // 2
                self.assertTrue(torch.equal(before[..., :-half], midpoint[..., half:]))
                self.assertTrue(torch.equal(after[..., half:], midpoint[..., :-half]))
                channel = int(vertical)
                self.assertTrue((after[channel, :, :half] < midpoint[channel, :, :1]).all())

    def test_batch_api_returns_three_valid_batches(self):
        batches = self.synth.batch([self._scene(160)], 12)
        self.assertEqual(len(batches), 3)
        for batch in batches:
            self.assertEqual(batch.shape, (12, 3, 64, 64))
        for layers in zip(*batches):
            self.assertValidTriplet(layers)


if __name__ == "__main__":
    unittest.main()
