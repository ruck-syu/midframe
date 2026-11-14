# MidNet: Midframe's learned motion model

A small all-convolution network (2.37 M parameters) that predicts, for the midpoint between two
frames, where each pixel's content is in each frame plus a blend mask, at 1/4 of its input
resolution. It runs on the Apple Neural Engine (~5–6 ms at 960×544); Midframe's Metal shader does
the warp at full resolution. It is distilled from [RIFE 4.25](https://github.com/hzwer/Practical-RIFE)
(MIT) and trained against real middle frames.

| file | what |
|---|---|
| `midframe_ml/student.py` | MidNet |
| `midframe_ml/rife_teacher.py` | the RIFE teacher (vendored IFNet) |
| `midframe_ml/prepare.py` | video → training triplets (`--held` for anime on twos/threes) |
| `midframe_ml/train.py` | distillation training, resumable, time-budgeted |
| `midframe_ml/export.py` | Core ML export + Neural Engine benchmark |
| `kaggle/` | Kaggle notebooks: prep, train, fine-tune; checkpoint hand-off scripts |
| `colab/` | the same training as a Colab notebook |
| `scripts/compare_clip.sh` | classic vs neural on any video, with side-by-side sheets |

```sh
uv sync
./scripts/setup_teacher.sh                       # RIFE 4.25 weights → third_party/rife425
uv run python -m midframe_ml.export --checkpoint kaggle/ckpt_ds_base/best.pt --out ../Models/MidNet.mlpackage --bench
./scripts/compare_clip.sh ~/clip.mp4 game         # score both engines on your footage
```

## Training so far

Three open films (Big Buck Bunny 60 fps, Sintel, Tears of Steel), 17 k triplets, on Kaggle T4s.
Held-out PSNR: 31.9 dB at 92 k steps, 32.2 dB at 150 k (RIFE teacher 28.2, cross-fade 19.5). The shipped
general model continues from 92 k for 32 k steps with 30% synthetic samples (`--synth 0.3`), and the anime
model is fine-tuned from it on 40 YouTube anime clips (`scripts/fetch_youtube_anime.py`, ≤30 fps only).

Compute: Kaggle gives this account 6 GPU hours a week (check before pushing; oversize runs sit queued
forever). Free Colab sessions started from the Colab CLI are reclaimed after 20–45 min, so
`colab/watch_synth.sh` pulls a checkpoint every 10 minutes and runs can resume on Kaggle.

## Fine-tuning on your content

```sh
ml/kaggle/finetune.sh anime ~/Videos/anime       # or: game ~/Videos/gameplay, video ~/Videos/shows
# … ~4 h on Kaggle …
ml/kaggle/fetch_finetuned.sh anime               # exports, compares, installs Models/MidNet-anime if better
./scripts/build-app.sh                           # bundle it
```

- **anime:** a few episodes (1080p preferred). Held drawings are collapsed and each triplet records
  its real time position, so drawings on twos and threes train correctly.
- **game:** 60 fps recordings, ideally 10–20 minutes each of 2–3 games you play.
- The clips are mixed with the film data (about 60% clips) so the model doesn't forget, and the
  fine-tuned model is only installed if it beats the general model on held-out parts of your clips.
- `DRY_RUN=1 ml/kaggle/finetune.sh …` only prepares the triplets, to check counts first.
