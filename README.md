<p align="center">
  <img src="website/public/icon.svg" alt="Midframe logo" width="72" height="72" />
</p>

<h1 align="center">Midframe</h1>

<p align="center">
  Real-time screen-capture frame generation for Apple Silicon Macs.<br />
  Capture any window or display with ScreenCaptureKit, estimate motion on the GPU + Neural Engine, and present smooth in-between frames in a click-through overlay.
</p>

<p align="center">
  <strong>v0.0.1 Alpha</strong> &middot; macOS 14.0+ &middot; Apple Silicon &middot; <a href="LICENSE">MIT License</a><br />
  <a href="#install-001-alpha">Install</a> &middot;
  <a href="#features">Features</a> &middot;
  <a href="#engines">Engines</a> &middot;
  <a href="#command-line">CLI</a> &middot;
  <a href="#benchmarks">Benchmarks</a> &middot;
  <a href="#known-limitations">Limitations</a>
</p>

<p align="center">
  <img src="docs/images/home-screen.png" alt="Midframe home screen showing Content Mode, Target, and Output settings" width="760" />
</p>

---

## Install (0.0.1 Alpha)

> [!IMPORTANT]
> The **0.0.1 Alpha** release is **self-signed (not Apple Developer ID signed or notarized)**. macOS Gatekeeper will block it on first launch until you remove the quarantine attribute or allow it in System Settings.

1. Download `Midframe-0.0.1.dmg` (or `Midframe-0.0.1.zip`) from the [**Latest Release**](https://github.com/ruck-syu/midframe/releases/latest).
2. Open the DMG and drag **`Midframe.app`** into **`/Applications`** (or extract the ZIP and move it there).
3. Remove the quarantine attribute so macOS lets it launch:
   ```sh
   xattr -dr com.apple.quarantine /Applications/Midframe.app
   ```
   *(Alternatively, try opening it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**.)*
4. Launch **Midframe** from `/Applications`, look for the three-frame icon in your menu bar, and grant **Screen Recording** permission when prompted.

> [!NOTE]
> Because the `.app` is signed with a persistent self-signed certificate (`Midframe Local Signing`), in-place auto-updates are pinned to that certificate and work across future self-signed releases — you only need to clear quarantine on your first install. Moving to a Developer ID release later will require one manual reinstall.

### Build from source

If you build locally, create a self-signed certificate once so macOS preserves your Screen Recording permission across rebuilds:

```sh
./scripts/setup-local-signing.sh   # one-time setup (separate keychain; login keychain untouched)
./scripts/build-app.sh             # outputs build/Midframe.app and build/Midframe-<version>.zip
open build/Midframe.app
```

| Signing mode | Command | Notes |
| --- | --- | --- |
| Local identity *(recommended for dev)* | `./scripts/setup-local-signing.sh` once, then `./scripts/build-app.sh` | Stable self-signed identity in `~/Library/Keychains/midframe-signing.keychain-db`. Permission survives rebuilds on this Mac. |
| Ad-hoc *(unsigned release)* | `SIGN_IDENTITY="-" ./scripts/build-app.sh` | No certificate needed. macOS treats every rebuild as a new app and may re-prompt for permission. |
| Developer ID | `SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" ./scripts/build-app.sh` | Stable Apple-issued identity; add `NOTARY_PROFILE=<profile>` to notarize and staple. |

The app version comes from [VERSION](VERSION) and uses bundle ID `dev.midframe.Midframe`.

---

## Features

Midframe runs in the menu bar with no Dock icon. Open the settings window from the menu bar popover to configure:

- **Targets:** Pick any app or whole display — including fullscreen games in separate Spaces and bundleless processes (terminal `mpv`, Wine/CrossOver games). Choose a specific window (such as Picture-in-Picture) or let Midframe pick the best one.
- **Content modes:**
  - **Anime:** Smooths camera pans and scrolling backgrounds without morphing hand-drawn frames — each drawing is shown as drawn and carried along with camera motion.
  - **Games:** Full per-pixel motion interpolation with the lowest-latency pacing. Always runs at native resolution.
  - **Movies & Shows:** Grain- and compression-tolerant interpolation with a steady delay so the audio offset stays fixed.
- **Frame rate:** `Off (1×)`, `2×`, `3×`, or **`Auto`** *(default; fills every display refresh — e.g. 24 → 120, 40 → 120)*. Changing content or frame rate while running restarts the session cleanly.
- **Engine:** **Neural** *(default)* or **Classic** — see [Engines](#engines).
- **Auto-Start:** Automatically start frame generation when configured native apps or Wine/CrossOver games launch.
- **Global shortcut:** Press **`⌃⌥F`** from anywhere (including inside a game) to start or stop. No Accessibility permission required. Configurable in Settings.
- **Video player offset:** Displays the audio delay to set in IINA, mpv, or VLC while running Anime or Movies & Shows mode.
- **Extras:** Optional half-resolution processing (less GPU; disabled for Games), live stats HUD, motion-tint debug view, and frame-dump inspector.

---

## Engines

### Neural *(default)*
Combines **MidNet** — a 2.4M-parameter learned motion model distilled from Practical-RIFE 4.25 on open films (training code in [`ml/`](ml/README.md)) — running on the Apple Neural Engine with the Classic GPU analysis:

- Source frames are downscaled on the GPU to `960×544` (with area-filter anti-aliasing for `> 2×` downscales); the model predicts bidirectional midpoint motion and a blend mask at `1/4` resolution.
- Warping still runs at full output resolution so edges stay sharp, and one inference per source pair serves every intermediate phase (`3×`, `Auto`).
- Inference is pipelined with capture; if a new frame arrives before inference finishes, Midframe uses the Classic fields instead of stalling.
- **Hybrid warp:** Static pixels (HUD, UI, subtitles) and clean Classic matches (exact block matches, dominant pans, scrolling text) win over the model's softer `1/4`-res fields. Everywhere else, the model decides.
- Bundled Core ML models: `Models/MidNet.mlpackage` (general), `Models/MidNet-anime.mlpackage` (anime fights, held drawings collapsed), and `Models/MidNet-game.mlpackage` (6-channel game fine-tune). If an anime model is missing, Anime mode falls back to the Classic anime warp.

### Classic
Pure GPU pipeline (zero Neural Engine usage) using tiled phase-correlation global motion and bidirectional coarse-to-fine block matching.

---

## Command Line

The same binary works as a CLI. When launched from a terminal, the terminal holds the Screen Recording permission.

```sh
swift build -c release                                 # or use build/Midframe.app/Contents/MacOS/Midframe
.build/release/Midframe list                           # list displays and windows with IDs
.build/release/Midframe app "Safari" --mode 2 --log    # 2× the largest Safari window
.build/release/Midframe window 12345 --mode auto       # fill every refresh (e.g. 40 → 120 fps)
.build/release/Midframe display 0 --mode 3
.build/release/Midframe selftest                       # offscreen accuracy + GPU timing suite
.build/release/Midframe eval ml/runs/heldout           # score both engines on held-out triplets
ml/scripts/compare_clip.sh clip.mp4 game               # compare on any video with side-by-side sheets
```

| Option | Meaning |
| --- | --- |
| `--content anime\|games\|video` | Content mode *(default: `games`)* |
| `--engine neural\|classic` | Motion engine *(default: `neural`)* |
| `--mode 1` | Passthrough, no added delay |
| `--mode 2` / `--mode 3` | At most 2 or 3 distinct output images per source frame |
| `--mode auto` *(default)* | A fresh frame on every display refresh |
| `--show-flow` | Tint generated frames by motion direction and magnitude |
| `--half-res` | Process at half resolution (~4× fewer pixels, softer image) |
| `--log` | Print stats to stdout |
| `--no-hud` | Hide the on-screen stats overlay |

Quit with `Ctrl-C` or **Quit Midframe** in the menu bar.

### HUD fields

| Field | Meaning |
| --- | --- |
| `src` / `raw` | Source frames whose content actually changed / frames ScreenCaptureKit delivered (including repeats) |
| `out` | Frames presented (one per vsync) |
| `gen` | Presented frames that were synthesized |
| `hold` | Vsyncs that had to repeat a frame because the next source frame wasn't ready (should be `~0`) |
| `glass` | Time from the content's moment to display (added latency) |
| `flow` | GPU time for pyramid + motion estimation per source frame |
| `model` | Neural Engine time per source frame and share of frames served by the model |
| `delay` | How far output trails real time so a "next" frame is always available |

---

## How It Works

```text
SCStream ─► ChangeDetector ──► FlowEstimator ────────────────────────► FrameStore (last 5 distinct frames)
            drop repeats,      tiled copy, luma pyramid 1/8…1/64,          │
            8×8 change mask    phase correlation on 5 tiles (global        │
                               motion), block matching on A's and B's      │
                               grids, change mask grown by the motion      │
                                                                           ▼
CADisplayLink ─► Pacer: content time r = vsync − delay ─► pick frames A,B around r, phase t
              ─► skip if identical to last vsync ─► Renderer warp ─► CAMetalLayer overlay
```

- **Change detection:** Per-window streams report every vsync even when nothing changed. A GPU diff recovers the true cadence and records changed `8×8` blocks.
- **Global motion (phase correlation):** FFTs on 5 large tiles recover dominant scrolling/panning motion to `~0.1 px`, avoiding the stripe aliasing and quantization of coarse block matching.
- **Block matching:** Coarse-to-fine 9-tap SAD (`±6 px` search at `1/64` scale), computed on both A's and B's grids.
- **Warp order:** (1) Fast-copy untouched regions outside the grown change mask; (2) Preserve static pixels (HUD/UI/subtitles) unless explained by dominant motion or crossed by a local object; (3) Evaluate candidate vectors (both fields, global motions, neighbors), trusting a side only when its own field agrees and doesn't land on static content.
- **Scene cuts:** Frames where more than half the image changes with no dominant motion are never interpolated.
- **Spaces:** In window mode, the overlay tracks the target's Space, hides when the window isn't on the current desktop, and clears history on every Space switch.
- **Pacing:** Delay is roughly one source interval + capture/flow latency + time to next vsync + jitter margin. Games adapt quickly for low latency; Anime and Movies & Shows keep a steady delay using a robust base frame period so A/V offset stays fixed.

---

## Benchmarks

### Real footage (`midframe eval`)

PSNR (dB) against the real middle frame across 300 held-out film triplets:

| Dataset | Classic | Neural | Crossfade | Neural better |
| --- | ---: | ---: | ---: | ---: |
| Big Buck Bunny (60 fps, end of film) | 25.2 | 25.7 | 20.8 | 98% |
| Sintel (end, mostly credits) | 19.2 | 22.3 | 16.9 | 100% |
| Tears of Steel (end, mostly credits) | 25.6 | 29.3 | 22.4 | 98% |
| Anime fight clips (held-out ends; anime mode) | 26.6 | 27.5 | 27.9 | 79% |

*On anime, plain crossfade still scores highest on PSNR because unpredictable drawing changes favor blur over a sharp pose in a slightly wrong position. The anime model wins clearly on camera pans; thin, fast effects (such as energy ribbons) can still tear.*

On synthetic self-test scenes, Neural is within `0.6 dB` of Classic or better everywhere. The general model was trained 32k extra steps with 30% synthetic data (`ml/midframe_ml/synthetic.py`); the hybrid warp's Classic fallback remains important for hard-edged UI and periodic scrolling text.

### Synthetic self-test (M1 Pro, 3456×2168)

| Scene | Generated | Oracle | Crossfade | Repeat (no FG) |
| --- | --- | --- | --- | --- |
| Text page scrolling 37 px/frame | 24–26 | 26–29 | 12 | 11–12 |
| Static HUD text, background panning 60 px | 27 | 23 | 22–23 | 21–22 |
| Textured object moving 96 px (interior) | 61–66 | — | — | — |
| Anime: drawing change during pan (anime / games) | 37–38 / 26 | — | — | 17–19 |
| Object moving 96 px with grain (video / games) | 27.4–27.9 / 27.2–27.6 | — | 18 | — |

### Timing & GPU utilization (M1 Pro, 3456×2168)

| Work | Time |
| --- | --- |
| Global motion + flow, per source frame | ~1.9 ms |
| Neural shrink (GPU) + inference (Neural Engine) | ~1 ms + 6–14 ms *(slower when ANE idles)* |
| Warp, whole screen panning (classic / neural) | 2.5 ms / ~3.5 ms |
| Warp, single moving object | 0.9 ms |
| Warp, static content | 0.56 ms *(0 ms when unchanged)* |

| Whole display at 2× | Before | Now |
| --- | ---: | ---: |
| Native resolution | 68% GPU | 38% GPU |
| Half resolution | — | 33% GPU |

*Roughly 20 percentage points of that is the WindowServer capture-plus-overlay floor (identical in passthrough mode). A `768×432` model export (`python -m midframe_ml.export --width 768 --height 432`, selected via `MIDFRAME_MODEL`) runs ~1.5× faster for ~−0.5 dB.*

---

## Known Limitations

- **Latency:** Interpolation waits for the next real frame, adding at least one source interval plus overhead. Best suited for 40–60 fps games and video, not competitive twitch input.
- **Occlusion bands:** Newly revealed or covered background can shimmer in a band as wide as the motion.
- **Very fast motion:** Global motion handles up to `±256 px` per frame; beyond that, fast objects crossing static background can lose corners.
- **Layer order:** Assumes static HUD sits in front of dominant motion and local moving objects sit in front of static content. Breaking that order can leave edge artifacts.
- **Coarse motion field:** `1/8`-resolution motion estimation can smear thin fast details (scrolling text over motion, particles).
- **Window mode:** The overlay floats above other apps even when the target window is behind them.
- **Neural model coverage:** Trained primarily on three open films plus small anime/game fine-tunes. Fine-tune on your own footage via `ml/kaggle/finetune.sh` for better domain results.
- **Permission loop:** If macOS keeps re-asking for Screen Recording permission after granting it, the stored grant belongs to a build with a different code signature. Run:
  ```sh
  tccutil reset ScreenCapture dev.midframe.Midframe
  ```
  then rebuild with `./scripts/setup-local-signing.sh` + `./scripts/build-app.sh` and grant permission once.

---

## Updates & Publishing

Versioned GUI builds with `MidframeReleaseRepository` set check `releases/latest/download/latest.json` over HTTPS on launch and every 24 hours (no GitHub API rate limits, no embedded tokens).

- **Self-signed alpha releases** pin updates to the same `Midframe Local Signing` leaf certificate, so verified in-place updates work across self-signed releases (SHA-256 check, designated-requirement validation, atomic swap, and crash rollback). Moving to a Developer ID build later requires one manual reinstall. Keep a private backup of the signing keychain and never commit it to Git.
- **Signed & notarized releases** add Apple Developer ID verification and notarization (see [SECURITY.md](SECURITY.md)). To publish a notarized release from a clean checkout with `jq`, `gh`, a Developer ID certificate, and a notary profile:

```sh
MIDFRAME_RELEASE_REPO=ruck-syu/midframe \
SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" \
NOTARY_PROFILE=fg ./scripts/release.sh CHANGELOG.md
```

CI runs `swift build`, `swift test`, website lint/build, and an offline ad-hoc `--check-package` verification on every push to `main`.

---

## More Information

- [CHANGELOG.md](CHANGELOG.md) — release history and notes
- [ml/README.md](ml/README.md) — MidNet architecture, training, and Core ML export
- [SECURITY.md](SECURITY.md) — vulnerability reporting and updater security model
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) — open-source attributions (Practical-RIFE, website deps)
- [LICENSE](LICENSE) — MIT License
