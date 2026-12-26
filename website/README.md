# Midframe website

Product site for Midframe, built as a static Next.js export. Every demo is procedural (Three.js or Canvas 2D), so there are no video or image assets.

```sh
npm install
npm run dev      # http://localhost:3000
npm run build    # static site in out/
```

## Where things live

| path | what |
|---|---|
| `lib/site.ts` | Facts the site shows: repo URL, download URL, minimum macOS, bundle id. The version is read from `../VERSION` at build time. |
| `lib/framegen.ts` | Shared timing math: output rate per mode, source-frame quantization, the illustrative delay model used in the product preview. |
| `components/FrameGenDemo.tsx` | The reusable split-view demo: one simulation clock, quantized source sampling, a draggable (and keyboard) divider, HUD, controls, fullscreen, motion-vector overlay. It pauses when off-screen. |
| `scenes/` | Scenes the demo renders: `hero` (Flythrough) and `game` (Three.js), `road` (Road trip), `anime` and `film` (Canvas 2D). WebGL scenes fall back to the 2D film scene when WebGL is unavailable. |
| `sections/` | One file per page section. |

## How the comparison works

Both sides read the same clock `t`. The original side renders the scene at `floor(t·fps)/fps`. The generated side renders at every animation frame (or at the output rate when that is below the browser's refresh rate), which is the ideal that interpolation aims for. The browser's real rAF rate is measured, and outputs above it are shown capped, with a note. Added latency is not simulated in the split view. The FAQ explains it. Technical diagrams load on demand beneath the FAQ.

## Before publishing

- `site.downloadUrl` is `null` because no release is published. While it is null, Get Midframe leads to the build-from-source steps. Set it to a real release asset to change that.
- `site.repoIsPublic` is `false` because the GitHub repository is private. The page says so next to the GitHub link.
- Measured numbers in Performance and Engines are copied from the repository README (M1 Pro, 3456 × 2168). Update both together.
