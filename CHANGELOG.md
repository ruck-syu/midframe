# Changelog

## 0.0.1 (Alpha) — 2026-12-31

Initial public alpha release of Midframe for Apple Silicon Macs (macOS 14.0+).

### Highlights
- **Real-time screen-capture frame generation** via ScreenCaptureKit with a click-through `CAMetalLayer` overlay paced to the display refresh rate (`2×`, `3×`, or `Auto`).
- **Content-aware modes** for **Games** (low-latency native resolution), **Anime** (camera-motion interpolation without morphing held drawings), and **Movies & Shows** (grain-tolerant interpolation with steady A/V delay).
- **Hybrid Neural + Classic motion engine** combining bundled Core ML MidNet models (`MidNet`, `MidNet-anime`, `MidNet-game`) on the Neural Engine with GPU block matching and phase-correlation global motion.
- **Menu bar app, Settings window, Auto-Start** (including Wine/CrossOver games and native apps), global shortcut (`⌃⌥F` by default), frame-dump inspector, and live stats HUD.
- **Signed auto-updater** with HTTPS-only fetching, SHA-256 verification, designated-requirement checks, atomic bundle swap, and crash rollback.
- **Runtime optimizations & compatibility**: 25 low-risk runtime optimizations across rendering, evaluation, recording, profile persistence, and update downloads; optional time-input support and tighter anti-aliasing downscale threshold in `NeuralFlow`; shortcut recorder clear-button layout cleanup.
- **CLI tools** (`list`, `app`, `window`, `display`, `selftest`, `eval`) in the same binary.

### Known alpha notes
- `VERSION` uses strict `0.0.1` (`MAJOR.MINOR.PATCH`) to satisfy the auto-updater version validator.
- **Self-signed (not notarized) build:** distributed as `Midframe-0.0.1.dmg` and `Midframe-0.0.1.zip` (auto-updater uses the ZIP). On first launch, run `xattr -dr com.apple.quarantine /Applications/Midframe.app` (or allow it in **System Settings → Privacy & Security**).
- Future releases signed with the same `Midframe Local Signing` certificate support pinned-leaf in-place auto-updates. Moving to a Developer ID signed release later will require one manual reinstall.
- See [README.md](README.md#known-limitations) for current latency, occlusion, and window-mode limitations.
