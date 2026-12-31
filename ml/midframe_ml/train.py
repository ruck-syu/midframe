"""Train MidNet by distillation from RIFE 4.25 plus real in-between frames.

Built for free GPU tiers (Kaggle, Colab): resumable from run/last.pt, stops cleanly before a
--hours budget runs out, float16 mixed precision on T4/P100 (bfloat16 where supported), and JPEGs
decoded on the GPU so a 2–4 core VM doesn't starve it.

Each batch mixes two kinds of samples:
  * t = 0.5 with the real middle frame as the target (ground truth from the video), and
  * random t in (0.05, 0.95) with RIFE's output as the target (3× and Auto need arbitrary phases).
Losses: Charbonnier + Laplacian-pyramid L1 on the synthesized frame, plus matching RIFE's flows and
blend mask (weight decays over training so the student can surpass the teacher on real frames).

    python -m midframe_ml.train --data data/triplets --run runs/v1 --steps 100000 --batch 32
"""
from __future__ import annotations

import os

# Apple GPUs (MPS) lack grid_sample's backward pass; let PyTorch run that one op on the CPU.
# Only matters for local smoke tests — real training runs on CUDA.
os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")

import argparse
import json
import math
import random
import time
from pathlib import Path

import torch
import torch.nn.functional as F
from torch.utils.data import DataLoader, Dataset

from .losses import (
    charbonnier,
    edge_aware_flow_smoothness,
    laplacian_loss,
    motion_weighted_charbonnier,
    moving_and_tail_metrics,
    multiscale_photometric_loss,
    ternary_census_loss,
)
from .rife_teacher import RIFETeacher
from .student import build_student, count_params, synthesize


# ----------------------------------------------------------------------------- data

class Triplets(Dataset):
    """Yields the three JPEGs of a triplet as raw bytes; decoding/augmentation run on the device."""

    def __init__(self, root: Path, split: str, contents: set[str] | None = None,
                 manifest: str | Path = "manifest.jsonl"):
        def normalize(content: str) -> str:
            return "game" if content == "games" else content

        self.root = root
        path = root / manifest
        rows = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]
        wanted = {normalize(content) for content in contents} if contents else set()
        self.rows = [r for r in rows if r["split"] == split and (not wanted or normalize(r["content"]) in wanted)]
        if not self.rows:
            raise SystemExit(f"no {split} triplets in {path}")

    def __len__(self):
        return len(self.rows)

    def __getitem__(self, i):
        """The three JPEGs as bytes, and the middle frame's time position (0.5 unless the row says)."""
        row = self.rows[i]
        return ([torch.frombuffer(bytearray((self.root / p).read_bytes()), dtype=torch.uint8) for p in row["frames"]],
                float(row.get("t", 0.5)))


def collate(batch):
    return batch   # list of ([a, b, c] byte tensors, t)


def decode(batch, device, crop: int | tuple[int, int] | None, *, random_scale_crop: bool = False):
    """Decode a batch of triplets on `device` (nvJPEG on CUDA) → three (B,3,H,W) float tensors and
    the middle frames' time positions (B,). Training: random crop, flips and time reversal,
    identical across each triplet. Scale augmentation crops a fraction of the largest fitting
    window at the output aspect ratio, then resizes to the requested dimensions."""
    from torchvision.io import decode_jpeg

    crop_size = (crop, crop) if crop and isinstance(crop, int) else crop
    times = [t for _, t in batch]
    fulls = []
    batch = [trip for trip, _ in batch]
    flat = [x for trip in batch for x in trip]
    if device.type == "cuda":
        imgs = decode_jpeg(flat, device=device)
    else:
        imgs = [im.to(device) for im in decode_jpeg(flat)]
    out = [[], [], []]
    for k in range(len(batch)):
        a, b, c = imgs[3 * k: 3 * k + 3]
        _, h, w = a.shape
        fulls.append(a)
        if crop_size:
            ch, cw = crop_size
            if random_scale_crop:
                scale = random.uniform(0.5, 1.0) * min(h / ch, w / cw)
                ch, cw = max(1, round(ch * scale)), max(1, round(cw * scale))
            y, x = random.randint(0, h - ch), random.randint(0, w - cw)
            a, b, c = (t[:, y:y + ch, x:x + cw] for t in (a, b, c))
            if (ch, cw) != crop_size:
                a, b, c = F.interpolate(torch.stack((a, b, c)).float(), size=crop_size,
                                        mode="bilinear", align_corners=False)
            if random.random() < 0.5:
                a, b, c = (t.flip(2) for t in (a, b, c))
            if random.random() < 0.1:
                a, b, c = (t.flip(1) for t in (a, b, c))
            if random.random() < 0.5:
                a, c = c, a
                times[k] = 1.0 - times[k]
        else:
            a, b, c = (t[:, : h - h % 32, : w - w % 32] for t in (a, b, c))
        for j, t in enumerate((a, b, c)):
            out[j].append(t)
    return [torch.stack(o).float() / 255 for o in out] + [torch.tensor(times, device=device), fulls]


# ----------------------------------------------------------------------------- losses

def _confidence_target(err):
    return 1.0 - ((err - 0.015).clamp(min=0.0) / 0.135).clamp(0.0, 1.0)


def psnr(x, y):
    return (10 * torch.log10(1.0 / F.mse_loss(x.clamp(0, 1), y).clamp_min(1e-10))).item()


def _teacher_targets(teacher, x0, xm, x1, t, real, teacher_rows, *, amp, amp_dtype):
    if teacher is None:
        return xm, None

    a = x0[teacher_rows]
    if a.shape[0] == 0:
        return xm, None

    inputs = (a, x1[teacher_rows], t[teacher_rows])
    with torch.autocast(device_type=x0.device.type, dtype=amp_dtype, enabled=amp):
        t_flow, t_mask, t_img = teacher(*inputs)
    t_flow, t_mask, t_img = t_flow.float(), t_mask.float(), t_img.float()
    if not (torch.isfinite(t_flow).all() and torch.isfinite(t_img).all()):
        t_flow, t_mask, t_img = teacher(*inputs)  # rare: redo at full precision

    target = torch.where(real[teacher_rows].view(-1, 1, 1, 1), xm[teacher_rows], t_img)
    if a.shape[0] != x0.shape[0]:
        target_rows = target
        target = xm.clone()
        target[teacher_rows] = target_rows
    return target, (t_flow, t_mask, t_img)


def _teacher_matching_losses(fields, flow_up, mask_up, teacher_rows, distill):
    if fields is None or distill == 0.0:
        zero = flow_up.new_zeros(())
        return zero, zero

    t_flow, t_mask, _ = fields
    count = t_flow.shape[0]
    loss_flow = (flow_up[teacher_rows] - t_flow).abs().mean((1, 2, 3)).sum() / count * 0.01 * distill
    loss_mask = (mask_up[teacher_rows] - t_mask).abs().mean((1, 2, 3)).sum() / count * 0.01 * distill
    return loss_flow, loss_mask


# ----------------------------------------------------------------------------- training

def pick_device(name: str) -> torch.device:
    if name != "auto":
        return torch.device(name)
    if torch.cuda.is_available():
        return torch.device("cuda")
    if torch.backends.mps.is_available():
        return torch.device("mps")
    return torch.device("cpu")


@torch.no_grad()
def evaluate(student, teacher, loader, device, max_batches=40):
    student.eval()
    s = te = cf = moving = worst = 0.0
    n = 0
    for i, raw in enumerate(loader):
        if i >= max_batches:
            break
        a, b, c, tm, _ = decode(raw, device, None)
        t = tm.view(-1, 1, 1, 1)
        flow, mask = student(a, c, t)
        out, _, _ = synthesize(a, c, flow, mask)
        scores = moving_and_tail_metrics(out, b, a, c)
        s += scores["psnr"]
        moving += scores["moving_psnr"]
        worst += scores["worst5_psnr"]
        if teacher is not None:
            te += psnr(teacher(a, c, t)[2], b)
        cf += psnr((a + c) / 2, b)
        n += 1
    student.train()
    return s / n, te / n, cf / n, moving / n, worst / n


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--data", type=Path, default=Path("data/triplets"))
    ap.add_argument("--manifest", default="manifest.jsonl", help="JSONL manifest relative to --data")
    ap.add_argument("--teacher", type=Path, default=Path("third_party/rife425/flownet.pkl"))
    ap.add_argument("--run", type=Path, required=True)
    ap.add_argument("--steps", type=int, default=100_000)
    ap.add_argument("--batch", type=int, default=32)
    ap.add_argument("--crop", type=int, default=256)
    ap.add_argument("--crop-w", type=int, default=0, help="crop width (defaults to --crop)")
    ap.add_argument("--crop-h", type=int, default=0, help="crop height (defaults to --crop)")
    ap.add_argument("--random-scale-crop", action="store_true", help="vary the crop scale before resizing")
    ap.add_argument("--grad-accum", type=int, default=1, help="micro-batches per optimizer step")
    ap.add_argument("--lr", type=float, default=4e-4)
    ap.add_argument("--workers", type=int, default=8)
    ap.add_argument("--device", default="auto")
    ap.add_argument("--contents", default="", help="only these content types, e.g. anime,video (fine-tuning)")
    ap.add_argument("--init", type=Path, help="start from this checkpoint (fine-tuning)")
    ap.add_argument("--arch", choices=["v1", "v2"], default=None, help="defaults to the checkpoint architecture or v1")
    ap.add_argument("--widths", default="",
                    help="channel widths per level (v1 default: 24,48,96,128,160)")
    ap.add_argument("--midpoint-only", action="store_true", help="train at the ground-truth frame time on every sample")
    ap.add_argument("--teacher-weight", type=float, default=1.0,
                    help="flow/mask distillation weight (0 turns off RIFE in midpoint-only training)")
    ap.add_argument("--game-losses", action="store_true", help="use motion and artifact losses and validation metrics")
    ap.add_argument("--confidence-head", action="store_true", help="learn per-pixel synthesis confidence")
    ap.add_argument("--eval-every", type=int, default=2000)
    ap.add_argument("--log-every", type=int, default=100)
    ap.add_argument("--save-every", type=int, default=500)
    ap.add_argument("--hours", type=float, default=0, help="stop and checkpoint after this long (0 = no limit)")
    ap.add_argument("--synth", type=float, default=0.0,
                    help="fraction of each batch made of synthetic large-motion / text / HUD samples (see synthetic.py)")
    a = ap.parse_args()
    if a.grad_accum < 1:
        ap.error("--grad-accum must be at least 1")
    crop_h = a.crop_h if a.crop_h > 0 else a.crop
    crop_w = a.crop_w if a.crop_w > 0 else a.crop
    crop = crop_h if crop_h == crop_w else (crop_h, crop_w)
    started = time.time()

    device = pick_device(a.device)
    torch.manual_seed(0)
    random.seed(0)
    a.run.mkdir(parents=True, exist_ok=True)
    contents = set(filter(None, a.contents.split(","))) or None

    if device.type != "cuda":
        a.workers = 0   # macOS spawns DataLoader workers (slow/fragile); decoding is cheap at smoke-test size
    train_ds = Triplets(a.data, "train", contents, manifest=a.manifest)
    val_ds = Triplets(a.data, "val", contents, manifest=a.manifest)
    loader = DataLoader(train_ds, batch_size=a.batch, shuffle=True, num_workers=a.workers, collate_fn=collate,
                        drop_last=len(train_ds) >= a.batch, persistent_workers=a.workers > 0)
    # A fixed, evenly spread validation subset so scores are comparable across runs.
    val_idx = list(range(0, len(val_ds), max(1, len(val_ds) // 40)))[:40]
    val_loader = DataLoader(torch.utils.data.Subset(val_ds, val_idx), batch_size=1, collate_fn=collate)

    resume = a.run / "last.pt"
    resuming = resume.exists()
    checkpoint = resume if resuming else a.init
    ck = torch.load(checkpoint, map_location="cpu", weights_only=not resuming) if checkpoint else None
    metadata = ck if ck is not None else {}
    checkpoint_arch = metadata.get("arch", "v1")
    arch = a.arch or checkpoint_arch
    if ck is not None and arch != checkpoint_arch:
        raise SystemExit(f"checkpoint was trained with architecture {checkpoint_arch}, requested {arch}")
    saved_widths = metadata.get("widths")
    if a.widths:
        widths_arg = tuple(int(w) for w in a.widths.split(","))
    elif saved_widths:
        widths_arg = tuple(saved_widths)
    else:
        widths_arg = (24, 48, 96, 128, 160) if arch == "v1" else None
    if resuming and saved_widths and tuple(saved_widths) != widths_arg:
        raise SystemExit(f"checkpoint was trained with widths {saved_widths}, requested {widths_arg}")
    midpoint_only = a.midpoint_only or bool(metadata.get("midpoint_only"))
    confidence_head = a.confidence_head
    head_name = "head" if arch == "v1" else "head2"
    upgrading_confidence = False
    if ck is not None:
        student_state = ck["student"]
        confidence_head = confidence_head or bool(ck.get("confidence_head"))
        head_weight = student_state.get(f"{head_name}.weight")
        if head_weight is not None:
            head_channels = head_weight.shape[0]
            confidence_head = confidence_head or head_channels == 6
            upgrading_confidence = confidence_head and head_channels == 5
    student = build_student(arch, widths=widths_arg, confidence_head=confidence_head, midpoint_only=midpoint_only)
    student = student.to(device)
    widths = tuple(student.widths) if hasattr(student, "widths") else widths_arg
    if ck is not None:
        load_state = getattr(student, "load_compatible_state_dict", student.load_state_dict)
        load_state(student_state)
    teacher = None if midpoint_only and a.teacher_weight == 0.0 else RIFETeacher(a.teacher).to(device)
    opt = torch.optim.AdamW(student.parameters(), lr=a.lr, weight_decay=1e-4)
    sched = torch.optim.lr_scheduler.LambdaLR(
        opt, lambda s: min(1.0, s / 1000) * 0.5 * (1 + math.cos(math.pi * min(s, a.steps) / a.steps)))
    amp = device.type == "cuda"
    # Native bfloat16 only (Ampere+). On T4/P100 PyTorch reports bf16 as "supported" via slow
    # emulation, which also disables loss scaling; use float16 + GradScaler there instead.
    native_bf16 = amp and torch.cuda.get_device_capability()[0] >= 8
    amp_dtype = torch.bfloat16 if native_bf16 else torch.float16
    scaler = torch.amp.GradScaler("cuda", enabled=amp and amp_dtype == torch.float16)

    best, step = -1.0, 0
    if resuming:
        if "opt" in ck:
            opt.load_state_dict(ck["opt"]); sched.load_state_dict(ck["sched"]); scaler.load_state_dict(ck["scaler"])
            if upgrading_confidence:
                # Retain the old moments and step. Start the new channel with zero first moment
                # and the mean second moment to avoid an inflated update at the inherited step.
                for param in student.get_submodule(head_name).parameters():
                    moments = opt.state[param]
                    for name, value in moments.items():
                        if torch.is_tensor(value) and value.shape == param[:5].shape:
                            new_channel = (
                                value.mean(dim=0, keepdim=True) if name == "exp_avg_sq" else torch.zeros_like(value[:1])
                            )
                            moments[name] = torch.cat((value, new_channel), dim=0)
        step = ck["step"]
        if bool(ck.get("game_losses")) == a.game_losses:
            best = ck.get("best", -1.0)
        print(f"resumed from {resume} at step {step} (best {best:.2f} dB)", flush=True)
    if ck is not None:
        del ck, student_state
    del metadata

    def student_checkpoint():
        return {"student": student.state_dict(), "arch": arch, "widths": widths,
                "midpoint_only": midpoint_only, "confidence_head": confidence_head,
                "game_losses": a.game_losses, "step": step}

    def save(path):
        torch.save({**student_checkpoint(), "opt": opt.state_dict(), "sched": sched.state_dict(),
                    "scaler": scaler.state_dict(), "best": best}, path)

    print(f"widths {widths} | device {device} | student {count_params(student) / 1e6:.2f}M params | "
          f"{len(train_ds)} train / {len(val_ds)} val triplets", flush=True)

    print(f"mixed precision: {amp_dtype if amp else 'off'}", flush=True)
    synth = synth_val = None
    if a.synth > 0:
        from .synthetic import Synth
        synth = Synth(device, crop=crop, seed=step)
        # A fixed synthetic validation set, made from validation frames.
        vs = Synth(device, crop=crop, seed=12345)
        vfull = [decode(raw, device, None)[4][0].float() / 255 for raw, _ in zip(val_loader, range(16))]
        synth_val = [vs.batch(vfull, 8) for _ in range(8)]
        print(f"synthetic samples: {a.synth:.0%} of each batch", flush=True)

    @torch.no_grad()
    def eval_synth():
        student.eval()
        tot = 0.0
        for sa, sb, sc in synth_val:
            f, m = student(sa, sc, torch.full((sa.shape[0], 1, 1, 1), 0.5, device=device))
            tot += psnr(synthesize(sa, sc, f, m)[0], sb)
        student.train()
        return tot / len(synth_val)
    t0 = time.time()
    out_of_time = False
    bad_steps = 0
    micro_batches = samples_since_log = 0
    opt.zero_grad(set_to_none=True)
    log = (a.run / "log.jsonl").open("a")
    while step < a.steps and not out_of_time:
        for raw in loader:
            if step >= a.steps:
                break
            if a.hours and time.time() - started > a.hours * 3600:
                save(a.run / "last.pt")
                print(f"time budget reached at step {step}; checkpoint saved, resume with the same command",
                      flush=True)
                out_of_time = True
                break
            x0, xm, x1, tm, fulls = decode(raw, device, crop, random_scale_crop=a.random_scale_crop)
            bsz = x0.shape[0]
            is_syn = torch.zeros(bsz, dtype=torch.bool, device=device)
            if synth is not None:
                k = max(1, round(bsz * a.synth))
                sa, sb, sc = synth.batch([f.float() / 255 for f in fulls], k)
                x0, xm, x1 = (torch.cat((x[:bsz - k], y)) for x, y in ((x0, sa), (xm, sb), (x1, sc)))
                tm = torch.cat((tm[:bsz - k], torch.full((k,), 0.5, device=device)))
                is_syn[bsz - k:] = True
            if midpoint_only:
                real = torch.ones_like(is_syn)
                t = tm
            else:
                # Half against the middle frame, half at random times against RIFE.
                t = torch.rand(bsz, device=device) * 0.9 + 0.05
                real = (torch.rand(bsz, device=device) < 0.5) | is_syn
                t = torch.where(real, tm, t)
            t = t.view(bsz, 1, 1, 1)
            # Gather the non-synthetic rows once for both inference and loss computation.
            teacher_rows = (~is_syn).nonzero(as_tuple=True)[0] if synth is not None else slice(None)
            target, teacher_fields = _teacher_targets(teacher, x0, xm, x1, t, real, teacher_rows,
                                                      amp=amp, amp_dtype=amp_dtype)

            aux = []
            with torch.autocast(device_type=device.type, dtype=amp_dtype, enabled=amp):
                if a.game_losses and arch == "v2":
                    flow, mask, conf, aux = student(x0, x1, t, return_confidence=True, return_aux=True)
                else:
                    flow, mask, conf = student(x0, x1, t, return_confidence=True)
            flow, mask = flow.float(), mask.float()
            out, flow_up, mask_up = synthesize(x0, x1, flow, mask)

            distill = a.teacher_weight * max(0.1, 1.0 - step / (0.5 * a.steps))
            if a.game_losses:
                loss_img = (motion_weighted_charbonnier(out, target, x0, x1)
                            + 0.15 * ternary_census_loss(out, target)
                            + 0.02 * edge_aware_flow_smoothness(flow, target))
                if aux:
                    loss_img = loss_img + 0.25 * multiscale_photometric_loss(aux, x0, x1, target, synthesize)
            else:
                loss_img = charbonnier(out, target)
            loss_img = loss_img + 0.5 * laplacian_loss(out, target)
            loss_flow, loss_mask = _teacher_matching_losses(teacher_fields, flow_up, mask_up, teacher_rows, distill)
            loss = loss_img + loss_flow + loss_mask
            conf_loss = None
            if conf is not None:
                conf_rows = real if a.game_losses and not midpoint_only else slice(None)
                conf_pred = conf[conf_rows]
                if conf_pred.shape[0]:
                    err = (out.detach()[conf_rows] - target[conf_rows]).abs().mean(dim=1, keepdim=True)
                    target_conf = _confidence_target(err)
                    conf_up = F.interpolate(conf_pred.float(), size=target_conf.shape[-2:],
                                            mode="bilinear", align_corners=False)
                    conf_loss = F.l1_loss(conf_up, target_conf)
                    loss = loss + 0.1 * conf_loss

            if not torch.isfinite(loss):
                # Never let a bad batch reach the weights; report where it came from.
                bad_steps += 1
                parts = {"inputs": torch.isfinite(torch.stack((x0, xm, x1))).all().item(),
                         "teacher": teacher_fields is None or torch.isfinite(teacher_fields[2]).all().item(),
                         "student_flow": torch.isfinite(flow).all().item(),
                         "student_mask": torch.isfinite(mask).all().item(), "params": all(
                             torch.isfinite(p).all().item() for p in student.parameters())}
                if conf is not None:
                    parts["student_confidence"] = torch.isfinite(conf).all().item()
                print(json.dumps({"step": step, "skipped_nonfinite": parts}), flush=True)
                if bad_steps > 50 or not parts["params"]:
                    raise SystemExit("too many non-finite steps / corrupted weights; stopping")
                continue
            scaler.scale(loss / a.grad_accum).backward()
            micro_batches += 1
            samples_since_log += bsz
            if micro_batches < a.grad_accum:
                continue
            scaler.unscale_(opt)
            grad_norm = torch.nn.utils.clip_grad_norm_(student.parameters(), 1.0)
            if not torch.isfinite(grad_norm):
                scaler.update()
                opt.zero_grad(set_to_none=True)
                micro_batches = 0
                bad_steps += 1
                print(json.dumps({"step": step, "skipped_nonfinite": {"gradients": False}}), flush=True)
                if bad_steps > 50:
                    raise SystemExit("too many non-finite steps / corrupted weights; stopping")
                continue
            scaler.step(opt)
            scaler.update()
            opt.zero_grad(set_to_none=True)
            micro_batches = 0
            bad_steps = 0
            sched.step()
            step += 1
            if step % a.save_every == 0:
                save(a.run / "last.pt")

            if step % a.log_every == 0:
                rec = {"step": step, "loss": loss.item(), "img": loss_img.item(), "flow": loss_flow.item(),
                       "mask": loss_mask.item(), "lr": sched.get_last_lr()[0],
                       "samples_per_s": samples_since_log / (time.time() - t0)}
                if conf_loss is not None:
                    rec["conf_loss"] = conf_loss.item()
                print(json.dumps(rec), flush=True)
                log.write(json.dumps(rec) + "\n"); log.flush()
                t0 = time.time()
                samples_since_log = 0
            if step % a.eval_every == 0 or step == a.steps:
                s, te, cf, moving, worst = evaluate(student, teacher, val_loader, device)
                rec = {"step": step, "val_psnr": s, "teacher_psnr": te, "crossfade_psnr": cf,
                       "moving_psnr": moving, "worst5_psnr": worst}
                score = s
                if synth_val is not None:
                    rec["synth_psnr"] = eval_synth()
                    score = 0.5 * (s + rec["synth_psnr"])   # best = good on both real and synthetic
                if a.game_losses:
                    score = 0.5 * (moving + worst)
                print(json.dumps(rec), flush=True)
                log.write(json.dumps(rec) + "\n"); log.flush()
                if score > best:
                    best = score
                    torch.save({**student_checkpoint(), "val_psnr": s, "moving_psnr": moving,
                                "worst5_psnr": worst}, a.run / "best.pt")
                save(a.run / "last.pt")
    log.close()
    if not out_of_time:
        print(f"done, best validation score {best:.2f} dB", flush=True)


if __name__ == "__main__":
    main()
