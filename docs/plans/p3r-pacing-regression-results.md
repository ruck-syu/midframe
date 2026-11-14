# Persona 3 Reload pacing regression follow-up

All live runs used the existing fullscreen game on the built-in 60 Hz display, no game input or display changes. Each CLI process ran for 12 seconds, then received SIGINT (with a kill fallback); T3 Code was reactivated after each run. No commit or push.

The table discards the first four HUD windows (startup); values are mean [min–max] of the remaining 0.5-second windows. These are sequential live observations, not a replay: source cadence and scene changed autonomously. In particular, final runs had ~30 fps source rather than the initial ~10–26 fps. Do not interpret cross-run averages as controlled equal-load benchmarks.

| Run | Source fps | Output fps | Glass ms | Delay ms | Presented offset ms | Drawable wait ms |
|---|---:|---:|---:|---:|---:|---:|
| Committed binary | 14.4 [10.0–30.5] | 57.2 [50.1–61.0] | 120.5 [82.3–139.1] | 121.8 [82.2–137.0] | — | — |
| Original changes, 2 drawables | 19.1 [13.9–25.7] | 37.2 [30.0–44.3] | 111.3 [107.6–115.0] | 109.5 [100.7–116.1] | 49.2 [41.7–63.5] | — |
| Only change: 3 drawables | 13.3 [5.7–22.0] | 52.0 [43.7–59.9] | 162.0 [78.0–197.5] | 164.1 [82.8–199.5] | 49.5 [33.8–66.6] | — |
| Baseline pacing/shaders + instrumentation | 20.5 [0.0–32.0] | 59.2 [51.9–60.4] | 72.8 [52.9–83.3] | 72.0 [43.4–83.5] | 27.0 [2.2–50.0] | 1.5 [0.0–3.6] |
| Qualified lock, 2 drawables | 25.1 [19.6–30.9] | 51.3 [41.1–60.3] | 79.8 [66.6–91.6] | 80.2 [66.6–101.7] | 38.3 [16.7–50.1] | 14.8 [3.3–20.6] |
| Qualified lock, 3 drawables, clean repeat | 29.8 [28.0–30.1] | 60.0 [59.8–60.2] | 67.4 [66.6–71.4] | 67.4 [66.6–73.0] | 29.7 [13.1–33.4] | 0.2 [0.0–1.8] |
| Final build, 3 drawables | 30.0 [27.9–31.9] | 59.9 [58.0–60.3] | 66.7 [66.4–66.7] | 66.7 [66.6–66.7] | 38.5 [33.4–50.1] | 3.3 [3.0–6.3] |

## Findings

1. **Two drawables block the display-link thread.** With identical qualified-lock code, the two-drawable run averaged 14.8 ms waiting in `nextDrawable`, versus 0.2 ms in the clean three-drawable run and 3.3 ms in the final repeat. Slower two-drawable windows had 10–21 ms average waits and 41–53 output fps. No drawable acquisitions returned nil. Three drawables alone improved the original regression from 37.2 to 52.0 average output fps, but could not solve its lock behavior.
2. **Grid alignment did not establish a stable cadence.** The original lock accepted variable integer-multiple gaps, used a changing median period to choose n, and retained starvation steps. With three drawables it reached 199.5 ms delay and Δ+128.8 ms. The qualified policy requires at least one second of distinct source timestamps with a consistent adjacent-gap multiple and cumulative grid phase. A contradictory gap releases the lock and clears steps immediately; reacquisition needs fresh evidence. Repeated callbacks on unchanged frames cannot qualify. Locked interval budget uses the qualified n, independent of the noisy interval estimate. Existing latency-step hysteresis is retained for genuinely stable sources. Final delay stayed 66.6–66.7 ms; remaining Δ is the continuous smoothing / two-interval cap residual, not accumulated lock steps.
3. **Output accounting was not newly broken.** The renderer-failure guard and `recordPresent` placement already exist in HEAD. Wait diagnostics show blocking rather than nil drawables; three drawables restore tick output without moving or artificially incrementing counters. `out` remains a per-tick output decision count (including an unchanged image retained by the layer), not independent physical presentation telemetry.
4. **Presented-time measurement is meaningful, but is not photon latency.** Both clocks use the media-time base; the handler records the specific drawable's `presentedTime - targetTimestamp`. A diagnostic build temporarily restored committed pacing, source interval selection, and shader source while retaining the same handler and wait counters. It also reported +33–50 ms during active generation (full run +2–50 ms), so a positive offset is not unique to the new lock. Final offset remained +33.4–50.1 ms. `glass` is target-based and omits this offset; no camera measurement was performed. Presented-handler averages include only submitted drawables, whereas `glass` also includes output ticks that reuse the existing drawable, so their averages cannot be summed as an exact photon-latency metric.

## Changes retained

- `Session.swift`: three drawables for games and other content.
- `Pacer.swift`: distinct-frame cadence qualification, one-second acquisition, rejection/reacquisition hysteresis, consistent qualified n.
- `Renderer.swift`, `Stats.swift`, `Session.swift`: mean drawable acquisition wait (`wait`, milliseconds) and acquisition failures (`miss`, count per HUD window).
- `SelfTest.swift`: warm up existing lock tests; model delivered histories monotonically when inference latency rises; add irregular on-grid cadence, short burst, unchanged history, lock rejection and reacquisition coverage.
- All pre-existing shader, edge, debug-view, capture-timeline, and other edits retained. Temporary baseline diagnostic source changes restored before final build.

## Exact representative lines

Committed binary (initial irregular source):

```
 src  12.0 fps (raw  45.9) │ out  57.9 │ gen  47.9 │ hold  6.0 │ glass 128.6 ms │ capture -8.0 ms │ flow 4.01 ms │ model 11.1 ms 100% │ delay 127.7 ms │ Games · auto · Neural 
```

Baseline pacing/shaders diagnostic (later ~30 fps source):

```
 src  30.0 fps (raw  56.0) │ out  60.0 │ gen  60.0 │ hold  0.0 │ glass  83.0 ms │ arrive -5.5 ms │ flow 3.94 ms │ model 14.4 ms  93% │ delay 82.7 [src33.1 ready21.0 lead16.6 m11.8 Δ+0.1] ms t0.50 present+50.0 ms wait3.1 miss0 │ Games · auto · Neural 
```

Final build:

```
 src  29.9 fps (raw  55.8) │ out  59.8 │ gen  59.8 │ hold  0.0 │ glass  66.7 ms │ arrive -5.1 ms │ flow 3.06 ms │ model 13.4 ms 100% │ delay 66.7 [src33.3 ready18.3 lead16.6 m1.5 Δ-3.1] ms t0.48 present+50.1 ms wait3.3 miss0 │ Games · auto · Neural 
 src  30.0 fps (raw  58.0) │ out  60.0 │ gen  58.0 │ hold  2.0 │ glass  66.6 ms │ arrive -5.0 ms │ flow 2.83 ms │ model 14.5 ms  93% │ delay 66.6 [src33.3 ready18.5 lead16.6 m2.9 Δ-4.6] ms t0.48 present+50.1 ms wait3.0 miss0 │ Games · auto · Neural 
 src  30.1 fps (raw  56.2) │ out  60.2 │ gen  58.2 │ hold  2.0 │ glass  66.7 ms │ arrive -5.0 ms │ flow 3.16 ms │ model 13.6 ms  93% │ delay 66.7 [src33.3 ready17.8 lead16.5 m3.9 Δ-4.8] ms t0.48 present+50.1 ms wait3.1 miss0 │ Games · auto · Neural 
```

## Verification and artifacts

- `swift build -c release`: PASS (existing unused-result warnings).
- `.build/release/Midframe selftest`: PASS, including all pacing and GPU image tests. Synthetic 60/120 Hz lock tests: zero step flips, phase-grid errors, or starvation during four seconds of callback/ready jitter; latency rise immediate, fall after ~1.5 seconds.
- `git diff --check`: PASS.
- Logs: `/tmp/p3r-{baseline,two,three,baseline-present,qualified-two,qualified-clean,final}.log`; full selftest `/tmp/p3r-final-selftest.log`; summary `/tmp/p3r-summary.json`. A preliminary qualified run that briefly overlapped selftest was discarded and repeated cleanly.
- All CLI test processes stopped. The pre-existing GUI-only Midframe process (PID 1435, no CLI arguments) was left untouched.

Short-run acceptance achieved under the final live condition: output ~60 fps, stable target-based delay 66.7 ms, below both the initial committed baseline and later active ~30 fps baseline pacing diagnostic. The exact initial irregular scene and long-run stability remain unverified; game input and settings were deliberately left untouched.
