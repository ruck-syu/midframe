# Midframe

Screen-capture frame generation for Apple Silicon Macs. It captures a window or display with ScreenCaptureKit, estimates motion on the GPU, synthesizes in-between frames and presents them in a click-through overlay that is paced to the display's refresh rate.

**Status:** packaged as a menu bar app with a settings window. Interpolation runs at 2×, 3× or "auto" (one frame per display refresh).

## The app

```sh
./scripts/build-app.sh        # → build/Midframe.app and build/Midframe-<version>.zip
open build/Midframe.app
```

Midframe runs in the menu bar (no Dock icon). The settings window lets you:

- pick the target: an app or a whole display. Apps on every desktop are listed, including fullscreen games in their own Space and processes without a bundle (mpv from a terminal, Wine/CrossOver games). Choose a specific window, such as a browser's Picture-in-Picture, or let Midframe pick the best one. The list refreshes every 3 s, and the choice is remembered.
- pick the **content** type:
  - **Anime:** smooths camera pans and scrolling backgrounds. Hand-drawn frames are never morphed: each drawing is shown as drawn and carried along with the camera motion.
  - **Games:** full per-pixel motion interpolation with the lowest-latency pacing. Always native resolution.
  - **Movies & Shows:** full motion interpolation that tolerates film grain and compression, with a steady delay so the audio offset stays fixed.
- pick the frame rate: Off (1×), 2×, 3× or Auto (default; 24 → 120, 40 → 120 …). Changing the content or frame rate while running restarts the session.
- pick the **engine**: Neural (default) or Classic, see [Engines](#engines)
- turn on half resolution (less GPU; not available for games)
- for Anime and Movies & Shows, read the audio delay to set in your video player (IINA, mpv, VLC …) while running
- toggle the stats overlay and the motion-tint debug view
- start/stop and see live source, output and generated fps plus latency

**⌃⌥F** starts and stops frame generation from anywhere, including inside a game. The shortcut needs no Accessibility permission. On first launch, grant Screen Recording permission when asked, or click "Open System Settings" in the window.

### Signing

| setup | command | notes |
|---|---|---|
| local identity (recommended for development) | `./scripts/setup-local-signing.sh` once, then `./scripts/build-app.sh` | Self-signed "Midframe Local Signing" identity in its own keychain (`~/Library/Keychains/midframe-signing.keychain-db`; your login keychain isn't touched). The code identity is stable, so the Screen Recording permission survives rebuilds. Works on this Mac only. |
| none | `./scripts/build-app.sh` without the local identity | Ad-hoc signature. **Avoid:** every rebuild changes the code hash, and macOS keeps asking for permission because the stored grant belongs to an older build. |
| Developer ID cert | `SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" ./scripts/build-app.sh` | Stable identity, so the permission survives rebuilds. |
| + notarization | `NOTARY_PROFILE=fg SIGN_IDENTITY=... ./scripts/build-app.sh` | Create the profile once with `xcrun notarytool store-credentials fg`. The build is stapled and passes Gatekeeper on any Mac. |

The version comes from `VERSION`. The bundle id is `dev.midframe.Midframe`.

### Updates and publishing

Open **About Midframe** in the menu bar popover or **Settings → About**. Versioned GUI builds check on launch and every 24 hours while running. A manual check resets the daily timer. The popover shows the available version. Downloads, installation and restart require a click. Unversioned `TEST_BUILD=1` builds and CLI sessions skip checks.

The updater fetches `releases/latest/download/latest.json` over HTTPS without using the rate-limited GitHub API. The release tag must be `vMAJOR.MINOR.PATCH`, with a `Midframe-MAJOR.MINOR.PATCH.zip` asset. The manifest supplies the version, notes, archive size in bytes and SHA-256 digest. Midframe checks the size and digest before extraction, then requires the signed app to satisfy the running app's macOS designated requirement, bundle ID and advertised version. Developer ID updates must keep the same team. Local builds require the same local certificate. Moving from local or ad-hoc builds to Developer ID requires a manual install.

**Private source repository.** The default `ruck-syu/midframe` is private. Anonymous checks will report an unavailable release until there is a public feed. Create an initialized public distribution repository with a default branch for **only** the ZIP, manifest and release notes. Set `MIDFRAME_RELEASE_REPO=owner/repository` when building the first distributed app and all subsequent releases. Changing the repository requires delivering a build with the new setting through the old channel or reinstalling manually. If binaries must stay private, this anonymous channel is unsuitable. Never ship a GitHub token in the bundle.

On the publishing Mac, ensure `jq` and the GitHub CLI are available and sign in with `gh auth login` using an account with Contents write access to the distribution repository. Install the Developer ID identity and create the notary profile as above. From a clean checkout, set `VERSION` to a higher stable version, prepare public release notes, then run the following with your actual repository and identity.

```sh
MIDFRAME_RELEASE_REPO=ruck-syu/midframe-releases \
SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" \
NOTARY_PROFILE=fg ./scripts/release.sh release-notes.md
```

The script builds, signs, notarizes and staples via `scripts/build-app.sh`, validates the package and publishes a latest GitHub Release. With a separate distribution repository, GitHub tags its default branch. Keep the corresponding source revision in the private repo. CI runs the offline `--check-package` path with ad-hoc signing. It needs no distribution secrets. Install the first signed ZIP manually in a writable Applications folder and reopen it there. A read-only disk image or App Translocation prevents in-place updates.

## Command line

Run with arguments, the same binary works as a CLI. When the binary runs from a terminal, the terminal holds the Screen Recording permission.

```sh
swift build -c release                                # or use build/Midframe.app/Contents/MacOS/Midframe
.build/release/Midframe list                          # displays + windows with ids
.build/release/Midframe app "Safari" --mode 2 --log   # 2x the largest Safari window
.build/release/Midframe window 12345 --mode auto      # fill every refresh (e.g. 40 → 120 fps)
.build/release/Midframe display 0 --mode 3
.build/release/Midframe selftest                      # offscreen accuracy + GPU timing test
.build/release/Midframe eval ml/runs/heldout          # score both engines on real frame triplets
ml/scripts/compare_clip.sh clip.mp4 game              # …on any video, with side-by-side sheets
```

| option | meaning |
|---|---|
| `--content anime\|games\|video` | content type (default games), see above |
| `--engine neural\|classic` | motion engine (default neural), see [Engines](#engines) |
| `--mode 1` | passthrough, no added delay |
| `--mode 2` / `--mode 3` | at most 2 or 3 distinct output images per source frame |
| `--mode auto` (default) | a fresh frame on every display refresh |
| `--show-flow` | tint generated frames by motion direction and magnitude |
| `--half-res` | process at half resolution (about 4× fewer pixels, softer image) |
| `--log` | print the stats to stdout |
| `--no-hud` | hide the on-screen stats |

Quit with Ctrl-C or choose **Quit Midframe** from the three-frame icon in the menu bar.

## HUD

| field | meaning |
|---|---|
| src / raw | source frames whose content actually changed / frames ScreenCaptureKit delivered (including repeats) |
| out | frames presented (one per vsync) |
| gen | presented frames that were synthesized |
| hold | vsyncs that had to repeat a frame because the next source frame wasn't ready (should be ~0) |
| glass | time from the content's moment to it being on screen. This is the added latency. |
| flow | GPU time for pyramid + motion estimation per source frame |
| model | Neural Engine time per source frame, and the share of frames that got the model (the rest use the classic fields) |
| delay | how far output runs behind real time so that there is always a "next" frame to interpolate towards |

## How it works

```
SCStream ─► ChangeDetector ──► FlowEstimator ────────────────────────► FrameStore (last 5 distinct frames)
            drop repeats,      tiled copy, luma pyramid 1/8…1/64,          │
            8×8 change mask    phase correlation on 5 tiles (global        │
                               motion), block matching on A's and B's      │
                               grids, change mask grown by the motion      │
                                                                           ▼
CADisplayLink ─► Pacer: content time r = vsync − delay ─► pick frames A,B around r, phase t
              ─► skip if identical to last vsync ─► Renderer warp ─► CAMetalLayer overlay
```

- **Change detection:** per-window streams report every vsync as "complete" even when nothing changed. A GPU diff recovers the real cadence and records which 8×8 blocks changed.
- **Global motion (phase correlation):** FFTs on 5 large tiles find dominant motions such as scrolling and camera pans to about 0.1 px. Block matching at 1/8 resolution can't resolve scrolling text, because the lines blur into periodic stripes (37 px looks like −3 px) and the field is quantized to 4 px. The global vectors are offered as preferred candidates to both the block matcher and the warp.
- **Block matching:** coarse-to-fine, 9-tap SAD, ±6 px search at 1/64 scale. It runs twice: once on A's grid and once on B's.
- **Warp**, in this order:
  1. **Fast path:** pixels outside the grown change mask are copied in one read.
  2. **Static pixels** (identical in A and B, such as HUD text, UI and subtitles) are copied exactly, unless a dominant motion explains them (the gaps between scrolling lines) or a local moving object passes over them.
  3. **All other pixels** loop over candidate vectors (both fields, the global motions, then neighbors). A side is trusted only if its own field agrees with the vector and it doesn't land on static content. Both sides agree → blend; one side agrees → use that side (disocclusion or occlusion).
- **Scene cuts:** when more than half the frame changes with no dominant motion, nothing is interpolated.
- **Spaces:** in window mode the overlay belongs to the target's Space and slides with it. It isn't shown until the target window is on the current desktop, so you can start Midframe before switching to a fullscreen game. History is cleared on every Space switch.
- **Content modes:** anime restricts interpolation to the dominant (camera/layer) motions. Pixels where a drawing changed show the temporally nearer real frame, shifted along the camera motion, so drawn frames are never morphed. Movies & Shows scales the colour-match thresholds for grain and compression.
- **Pacing:** the delay is about one source interval plus capture/flow latency plus the time to the next vsync, with a jitter margin. Games adapt it quickly to keep latency low. Anime and Movies & Shows keep it steady, using a robust base frame period, so the A/V offset stays fixed and duplicate frames (static shots, drawings on twos) don't stretch it.

## Engines

**Neural** (default) adds MidNet, a small learned motion model (2.4 M parameters, distilled from RIFE 4.25 on open films; training code in [`ml/`](ml/README.md)), running on the Neural Engine:

- Each source frame is shrunk on the GPU to 960×544 and the model predicts, for the midpoint, where every pixel's content is in each frame plus a blend mask, at 1/4 of that size. The warp runs at full resolution, so output sharpness doesn't depend on the model's input size. Other phases (3×, auto) follow each motion trajectory back to the midpoint, so one inference serves every phase.
- The model is pipelined with capture: it gets a whole source interval, and a frame that arrives while the previous inference is still running uses the classic fields instead of waiting.
- **Hybrid warp:** the classic analysis still runs. Static pixels (HUD, UI, subtitles) are decided exactly as in the classic warp. A clean classic match (exact block match, or a good match on a dominant motion such as a pan or scroll) wins, because the model's soft 1/4-res fields blur rigid edges and miss periodic motion like scrolling text. Everywhere classic has no clean answer (deforming, blurred, noisy real content) the model decides.
- **Anime** uses `Models/MidNet-anime.mlpackage`, fine-tuned on 40 anime fight clips (≤30 fps uploads only; held drawings collapsed so the model learns real drawing-to-drawing motion). Each content mode uses `Models/MidNet`, `Models/MidNet-anime`, or `Models/MidNet-game` when present, else the general model; without an anime model, anime falls back to the classic anime warp.

**Classic** is the GPU-only pipeline described below.

Real footage (`midframe eval`, PSNR against the real middle frame, 300 held-out film triplets):

| | classic | neural | crossfade | neural better |
|---|---|---|---|---|
| Big Buck Bunny (60 fps, end of film) | 25.2 | 25.7 | 20.8 | 98% |
| Sintel (end, mostly credits) | 19.2 | 22.3 | 16.9 | 100% |
| Tears of Steel (end, mostly credits) | 25.6 | 29.3 | 22.4 | 98% |
| Anime fight clips (held-out ends; anime mode) | 26.6 | 27.5 | 27.9 | 79% |

On anime, a plain cross-fade still scores highest by PSNR: drawings change unpredictably, and PSNR rewards blur over a sharp frame in a slightly wrong pose. The anime model wins clearly on pans and camera moves; its weak spot is thin, fast effects (energy ribbons), which it can tear.

On the synthetic self-test scenes, which are classic's home ground, neural is within 0.6 dB of classic or better everywhere. The general model was trained 32 k more steps with 30% synthetic samples (fast pans, hard-edged objects, scrolling text, HUD overlays; `ml/midframe_ml/synthetic.py`); it gained little on those samples themselves, which the 1/4-res motion output struggles to represent, so the hybrid's classic fallback remains important there.

Model cost per source frame at 3456×2168: shrink ~1 ms (GPU) + inference 6–14 ms (Neural Engine; the Neural Engine is slower when idle between frames). The neural warp costs ~3.5 ms per output frame for a whole-screen pan (classic: 2.5 ms). A 768×432 model is ~1.5× faster for −0.5 dB (`python -m midframe_ml.export --width 768 --height 432`, then point `MIDFRAME_MODEL` at it).

## Measured (M1 Pro, 3456×2168)

`selftest` uses synthetic frames with known ground truth. PSNR is in dB; "oracle" means warping with the exact true motion.

| scene | generated | oracle | crossfade | repeat (no FG) |
|---|---|---|---|---|
| text page scrolling 37 px/frame | 24–26 | 26–29 | 12 | 11–12 |
| static HUD text, background panning 60 px | 27 | 23 | 22–23 | 21–22 |
| textured object moving 96 px (interior) | 61–66 | | | |
| anime: character drawing changes during a pan (anime mode / games mode) | 37–38 / 26 | | | 17–19 |
| object moving 96 px with film grain (video mode / games mode) | 27.4–27.9 / 27.2–27.6 | | 18 | |

GPU time per frame, from the self-test:

| work | time |
|---|---|
| global motion + flow, per source frame | ~1.9 ms |
| warp, whole screen panning | 2.5 ms |
| warp, one moving object | 0.9 ms |
| warp, static content | 0.56 ms (and 0 when nothing new arrived) |

System GPU utilization, whole display at 2×:

| | before this round | now |
|---|---|---|
| native resolution | 68% | 38% |
| half resolution | | 33% |

About 20 points of that is the capture-plus-overlay floor (passthrough mode costs the same), which is WindowServer's work.

## Known limitations

- **Latency:** interpolation must wait for the next real frame, so latency is at least one source interval plus overhead. It works best for 40–60 fps sources, not for twitchy competitive input.
- **Occlusion bands:** background revealed or covered between frames can shimmer slightly in a band as wide as the motion, because the field is unreliable exactly where there is nothing to match.
- **Very fast motion:** global motion covers ±256 px per frame. Beyond that, objects crossing static background lose their corners in generated frames.
- **Layer order:** static content is assumed to be in front of dominant motion (HUD over a panning world), and local moving objects in front of static content. Content that breaks this (a static object in front of a moving local object) can show artifacts at its edges.
- **Coarse motion field:** motion is estimated at 1/8 resolution, so thin fast-moving details (text scrolling over a moving background, particles) can smear. Transparent and UI overlays are not separated from the scene.
- **Window mode:** the overlay floats above other apps even when the target is behind them.
- **Neural engine:** trained on three open films so far. Fine-tuning on your own anime and gameplay (`ml/kaggle/finetune.sh`) is what will make it shine on that content.
- **Permission loop:** if macOS keeps asking for permission after you allow it, the stored grant belongs to a build with a different signature. Run `tccutil reset ScreenCapture dev.midframe.Midframe`, build with the local identity and grant once.
