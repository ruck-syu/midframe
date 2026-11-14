# Midframe: reducing latency and artifacts in games

Plan written 2026-11-14 against `main` at `c06378e`. Nothing in the source was changed to produce it.

Trigger: Persona 3 Reload under Wine, ~30 fps fullscreen on a MacBookPro18,1 (display at 60 Hz), Midframe at `content=games, mode=auto, engine=neural`. Report: "too much artifaction, also the latency is very high".

Line numbers refer to files in `Sources/Midframe/` unless a path is given.

## Executive summary

1. **The pacing mode is the root of both complaints.** In `auto` mode the output phase is continuous and not aligned to the source frames. With a 30 fps source on a 60 Hz display this means *every* displayed frame is synthetic (the HUD shows `gen ≈ out ≈ 60` with `src ≈ 30`; if real frames were shown, `gen` would be ≈ 30), at phases such as 0.3 / 0.8 instead of 0.5. Real frames are never shown as captured, so every artifact is visible 100% of the time, and the pacer has to hold back a full source interval.
2. **The ~75 ms is accounted for**: 33 ms (one source interval) + ~14 ms (frame ready: flow + shrink + 13.5 ms model) + up to 16.7 ms (display-link lead at 60 Hz) + ~10 ms (jitter margin that has ratcheted up; inferred). Only 16.7 ms (half a source interval) is inherent to 2× interpolation of a 30 fps source.
3. **Largest fix: cadence-locked pacing** (snap the delay to the vsync grid so real frames are shown as real and generated frames sit at exactly k/N). Expected: 75 → 50 ms at 60 Hz with the current model, 42 ms at 120 Hz, and half as many generated frames on screen. With a faster ready path (warm Neural Engine or classic) and a deferred render: 33 ms at 60 Hz, 25–33 ms at 120 Hz.
4. **Usable today without code changes**: run `--mode 2` instead of auto, and set the built-in display to 120 Hz. `--mode 2` already shows real frames half the time; 120 Hz halves the display-link lead.
5. **The negative `capture` value is not a bug.** ScreenCaptureKit delivers a frame a few ms before the vsync at which the window server shows it; the field measures `arrival − displayTime`. It is mislabeled as a cost, nothing more.
6. **Artifacts have three likely shader causes that can be tested in a day** once the branch debug view is available live: (a) the static-pixel rule freezes any single pixel that coincidentally matches between A and B whenever a dominant motion exists (`|| anyGlobal`, `Renderer.swift:305`); (b) the hybrid lets an unverified one-sided classic candidate override the model wherever the model's two samples differ by 0.1 (`Renderer.swift:385`), which fine high-contrast texture does all the time; (c) no out-of-frame handling, so a camera pan smears the clamped edge column into a band at the frame border.
7. **There is no gating today**: a frame pair is skipped only for the crude cut test (`Capture.swift:158`). A per-frame confidence gate that falls back to showing the real frame is the cheapest guard against "garbage" frames.
8. **The evaluation does not reproduce the live condition.** `midframe eval` runs on 960-wide triplets, so the model sees them 1:1; live, a 3456×2168 capture is shrunk 3.6×/4.0× (anisotropically) before the model. The existing game clip scores 33.25 dB neural vs 32.77 classic under eval, which says little about the Persona case. A native-resolution game test set is a prerequisite for every artifact fix.
9. **Model work fits the 6 GPU h/week budget** as one 2 h fine-tune per week: game footage first (60 fps recordings, every other frame as ground truth), then a confidence output channel plus synthetic translucent-HUD, perspective and frame-border samples.
10. **Not recommended now**: extrapolation (removes the inherent delay but needs a different model and is much worse at disocclusion), a smaller model input (faster, but coarser flow is the opposite of what the carpet needs), and `presentsWithTransaction` (adds latency).

## 1. Where the 75 ms comes from

### 1.1 What the HUD measures

- `glass` is `targetTimestamp − contentTime` averaged over presents (`Session.swift:349`, `Stats.swift:75-98`). For a generated frame `contentTime = r = target − pacer.delay` (`Session.swift:310`), so `glass` equals `delay` by construction; that is why the two HUD fields track each other (136.6 vs 137.4 ms after refocus).
- It is anchored on the window server's display time of the source frame (`Capture.swift:128-130`). That is the right anchor: it is the delay relative to what the user would have seen without Midframe.
- It does **not** include: whether the drawable actually reaches the glass at `targetTimestamp` (section 1.4), panel response, or the game's own input-to-present latency under Wine.

### 1.2 The delay formula

`Pacer.updateDelay` (`Pacer.swift:31-41`):

```
wanted = interval + max(readyLatency, 0) + max(target − now, 0) + jitterMargin
```

| term | source | 30 fps source, 60 Hz | 30 fps source, 120 Hz | notes |
|---|---|---|---|---|
| `interval` | EMA (α = 0.1) of display-time gaps between 2 and 250 ms, `FrameStore.swift:48-53`; games use this, not the robust `baseInterval` (`Session.swift:308`) | 33.3 ms (35.7 at 28 fps) | same | Hitches are averaged in. 8 fps after refocus → 125 ms, which is the 137 ms reading. |
| `readyLatency` | EMA of `store.push` time − display time, `FrameStore.swift:55-56` | ≈ 14 ms (10–17) | same | −5 (arrival before display) + ~1 (change detect, blocking) + ~4 (`flow.process`, two `waitUntilCompleted`, `FlowEstimator.swift:361,440`, plus CPU phase correlation) + ~1 (shrink) + 13.5 (model, `Capture.swift:186-198`). Classic engine: ≈ 0. |
| `target − now` | display-link lead at the time `tick` runs | ≤ 16.7 ms | ≤ 8.3 ms | Hypothesis: the callback fires about one refresh before `targetTimestamp`. Not logged today. |
| `jitterMargin` | 1.5 ms floor, +1.5 ms per starvation episode, cap 20 ms (`Pacer.swift:16,46-51`); decays 0.002 ms per tick (`Pacer.swift:32`) | ≈ 10 ms (inferred) | ≈ 6 ms (guess) | The decay is per tick: 0.12 ms/s at 60 Hz. One starvation every 12 s keeps it from falling. A game wobbling between 28 and 32 fps starves far more often than that. |
| **sum** | | **≈ 74 ms** (measured 71–77) | **≈ 62 ms** (estimate) | |

The margin is the only term not directly observable from the HUD; 10 ms is what is left after the other three. Phase 0 adds the breakdown to the log so this stops being an inference.

### 1.3 Inherent versus avoidable

To show the midpoint of A and B, B must exist. The earliest schedule is: midpoint shown the moment B is usable, B itself half an interval later. So B, and therefore everything, is late by **I/2 = 16.7 ms** at 30 fps for 2×. In general the floor is I·(N−1)/N, set by the first generated phase of each pair: I/2 for 2×, 2I/3 for 3×.

The pacer instead always reserves a full `interval`. That is only necessary when the phase is continuous (auto mode with an unaligned delay), where a frame at t → 0⁺ of the pair (A, B) can be requested.

| part of today's 74 ms | ms | status |
|---|---|---|
| half a source interval | 16.7 | inherent to 2× interpolation |
| the other half | 16.7 | avoidable: phase-locked / fixed-multiplier pacing |
| model inference | 13.5 | reducible to ~7 (warm ANE) or 0 (classic) |
| flow + change detect + shrink − early arrival | ~1 | fine |
| display-link lead | ≤ 16.7 | reducible: 120 Hz (8.3), deferred render (~5) |
| jitter margin | ~10 | mostly avoidable: per-second decay, grid snapping |

### 1.4 Terms outside the HUD number

- **Drawable queue.** `maximumDrawableCount = 3`, `displaySyncEnabled = true` (`Overlay.swift:45-46`), and `cmd.present(drawable)` with no time (`Renderer.swift:469`). `tick` draws at most once per vsync, so in steady state nothing queues and the third drawable costs nothing. If the GPU is saturated by the game and a warp takes longer than a refresh, one extra frame can queue: worst case +16.7 ms at 60 Hz. Setting the count to 2 caps that.
- **Compositor.** Unknown whether a frame committed in `tick` is on glass at `targetTimestamp` or one refresh later; this depends on whether the window server composites the overlay or scans it out directly. Possible +0 or +16.7 ms at 60 Hz. Measurable with `drawable.addPresentedHandler` (`presentedTime − target`).
- **GPU contention.** At 3456×2168 the self-test on this machine gives flow 3.5 ms, neural warp 4.1 ms, change detect 0.9 ms per delivery. In auto mode that is roughly 3.5 + 2 × 4.1 + 2 × 0.9 ≈ 13.5 ms of GPU per 33 ms source frame, taken from a game that may itself be GPU-bound. Hypothesis: Midframe lowers the game's own frame rate and worsens its frame pacing. Check: the game's fps counter with Midframe off, in `--mode 1`, and in auto.

### 1.5 The negative `capture` value

`stats.recordCapture(latency: arrival − displayTime)` (`Capture.swift:172,198`). `displayTime` is `SCStreamFrameInfo.displayTime` converted from mach ticks. The frame reaches the process 3–8 ms *before* that timestamp, so the value is negative.

Hypothesis (consistent with the data, not confirmed from documentation): the timestamp is the vsync at which the window server will scan the frame out, and the capture copy is handed over when compositing finishes, slightly earlier. The code already expects this: `FrameStore.swift:56` accepts latencies down to −50 ms and the pacer clamps with `max(readyLatency, 0)`.

Consequences:
- Nothing to fix in the pipeline. Rename the HUD field (e.g. `arrive −5.2 ms`) or show `ready` (display → usable) instead, which is the number that matters.
- It is good news: capture gives back ~5 ms of the processing budget.
- To confirm: log `(displayTime − link.targetTimestamp) mod refresh`. If the hypothesis holds the result is constant (≈ 0), and that same fact is what makes cadence locking (section 2, item L1) work.

### 1.6 The 137 ms spike after refocus

`src 8 fps` means gaps of ~125 ms, all under the 250 ms acceptance limit, so `interval` climbs toward 125 ms; `delay` follows at 25% per tick upward and only 2% per tick downward (`Pacer.swift:40`): a half-life of 0.57 s at 60 Hz, on top of the interval EMA's own recovery. Roughly 1.5–2 s of excess latency after every hitch. Fix in L3.

## 2. Latency reduction options

Savings are for a 30 fps source. "Grid" numbers assume source display times lie on the display's vsync grid (section 1.5), which makes the achievable delay a multiple of the refresh period.

| # | change | 60 Hz | 120 Hz | effort | risk |
|---|---|---|---|---|---|
| L0 | User setting: `--mode 2` and 120 Hz display | lead −8 ms at 120 Hz; real frames shown | | none | none |
| L1 | Cadence-locked pacing | 75 → 50 | 62 → 42 | 1–2 days | medium (pacing regressions on video/anime: keep games-only at first) |
| L2 | `(N−1)/N` interval for fixed multipliers | −16.7 in `--mode 2` | −16.7 | 1 hour | low |
| L3 | Margin and interval hygiene | −5 to −10 steady, −1 s recovery after hitches | same | half a day | low |
| L4 | Faster ready path: warm ANE | 50 → 33 with L5 | 42 → 33 | 1 day | medium (power, collisions) |
| L5 | Deferred render (late latch) | 50 → 33 with L4 or classic | 33 → 25 with classic | 1–2 days | medium (missed vsyncs) |
| L6 | Deadline-aware engine choice | avoids +16.7 spikes | same | half a day | low |
| L7 | 2 drawables, presented-time check | 0 typical, −16.7 worst case | −8.3 worst case | 1 hour | low |
| L8 | Extrapolation | → ~20–25 | → ~15–20 | weeks + training | high |

### L1. Cadence-locked pacing (largest single gain)

Today (`Pacer.decide`, `Pacer.swift:58-72`) auto mode uses `t = (r − a)/span` as is, and a real frame is shown only if `t ≤ 1e-4`, which an unaligned delay essentially never produces.

Change: when the source cadence is an integer number of refreshes (30 on 60, 30/40/60 on 120), round `delay` **up to a whole number of refresh periods** relative to the source grid, and snap `t` to the nearest k/n where `n = round(span / refresh)`. Then `r − a` is an exact multiple of the refresh period, the real frame is shown at k = 0, and generated frames are at exactly k/n.

Resulting delay (B ready at `b + ready`; the tick that can use it is the first one at or after that; that tick targets one refresh later; the midpoint's content time is `b − I/2`):

| ready path | ready after display | 60 Hz delay | 120 Hz delay |
|---|---|---|---|
| neural, cold ANE (today) | ~14 ms | 50.0 ms | 41.7 ms |
| neural, warm ANE | ~8 ms | 50.0 ms (33.3 with L5) | 33.3 ms |
| classic | ~0–1 ms | 33.3 ms (needs a 2–3 ms deferral, L5) | 33.3 ms (25.0 with L5) |

Side effects, all wanted: half the displayed frames are untouched real frames; generated frames are at t = 0.5 where the model is evaluated directly (no fixed-point iteration, `Renderer.swift:328-334`); one warp per source frame instead of two (≈ 4 ms GPU returned to the game per source frame).

Irregular frames (a 50 ms gap = 3 refreshes): n = 3, phases 1/3 and 2/3, which the existing shader handles. A gap the pacer did not anticipate produces one held vsync, same as today.

Files: `Pacer.swift` (`updateDelay`, `decide`, new `refresh` input), `Session.swift:308-311` (pass the refresh period and the source grid phase), `SelfTest.swift:528` (`testPacer` cases). Keep the current behaviour for `steadyPacing` content and for sources that are not on the grid (e.g. 24 fps on 60 Hz).

Verify: HUD `gen ≈ src` (not ≈ out), `hold < 1/s`, `delay` equal to a multiple of the refresh period, a log of `t` per tick showing only {0, 0.5}.

### L2. Fixed multipliers only need I·(N−1)/N

`wanted` uses the whole `interval` even for `--mode 2`, where the first generated phase is at I/2. Use `interval * (N−1)/N` when `multiplier >= 2` (`Pacer.swift:33`). Independent of L1 and useful before it lands. Verify with a pacer unit test and `hold` staying near 0 in `--mode 2`.

### L3. Margin and interval hygiene

- Decay `jitterMargin` per second, not per tick (`Pacer.swift:32`): e.g. 1 ms/s regardless of refresh rate, and cap at 8 ms for games (20 ms today).
- For games use a robust interval: median of the last 8 gaps, or the existing `baseInterval` (`FrameStore.swift:73-84`), instead of the EMA that swallows hitches.
- Shrink faster when healthy: if there has been no hold for ~0.5 s, move `delay` down at 10% per tick instead of 2%.
- Bound `wanted` to 2 × the robust interval so a stall cannot push latency past ~70 ms.

With L1 in place the margin's job is mostly taken over by grid rounding, so this matters most for unlocked sources.

### L4. Faster ready path

- **Keep the Neural Engine warm.** Self-test, back to back: 7.1 ms median. Live at 30 fps: 13–14 ms. The difference is the engine idling between frames (the README says the same). Option: start a throwaway inference timed to finish just before the next expected arrival (`expected arrival − 8 ms`, on `neuralQueue`). Saves ~6 ms of `ready`. Risks: battery and heat, and a real frame arriving while the dummy runs costs up to 7 ms that once. Measure with `MIDFRAME_WARM=1` behind a flag first.
- **GPU instead of ANE**: already switchable (`MIDFRAME_UNITS=gpu`, `NeuralFlow.swift:108-113`); `ml/midframe_ml/export.py --bench` prints both. It takes GPU time from the game, so expect it to lose in the real scenario. Measure, do not assume.
- **Smaller input (768×432)**: ~1.5× faster for −0.5 dB on films (README). Not recommended for this case: it makes the flow grid coarser (one vector per 18 px at 3456 wide), which works against the artifact goals.
- **fp16** is already what the export does (`export.py:45`). Nothing to gain.
- Remove the per-inference CPU copy (`NeuralFlow.swift:183-202`, a 136×240×5 loop per frame): small, well under 1 ms. Low priority.

### L5. Deferred render

`tick` runs about one refresh before its target and must decide immediately. If B becomes ready 2–9 ms after the tick, a whole refresh is lost. Instead: if the pacer wants a pair whose B is not in the store yet but is in flight, re-check at a deadline (target − ~7 ms at 60 Hz; warp 4 ms + margin) using a `DispatchSourceTimer` or by blocking `tick` briefly on a semaphore signalled from `store.push`. Falls back to today's behaviour (hold) if B still is not there.

Risk: a late commit misses the vsync and shows as a hold. Needs the presented-time instrumentation (T4) to tune the deadline. Do after L1.

### L6. Deadline-aware engine choice

`Capture.swift:186-196` already skips the model when the previous inference is still running. Extend: when the inference would finish after the tick that needs it (known from the EMA of model time and the grid), push the frame with classic fields immediately instead of waiting. Never let the model add a whole refresh.

Caveat: mixing engines frame to frame changes the look of generated frames. Prefer a hysteretic switch (whole seconds on one engine) over per-frame mixing.

### L7. Two drawables

`maximumDrawableCount = 2` for games (`Overlay.swift:45`). No steady-state change expected; it bounds the queue under GPU saturation. Check `nextDrawable()` does not start timing out (HUD `out` stays at the refresh rate).

Not recommended: `presentsWithTransaction` (ties presentation to Core Animation transactions and adds delay) and `present(_:atTime:)` (no benefit while there is one draw per vsync).

### L8. Extrapolation

Predict the frame after B from (A, B): no need to wait, delay ≈ ready + lead ≈ 15–25 ms. Costs: disocclusions cannot be filled at all (only guessed), any change of velocity overshoots, HUD and cuts get worse, and the hybrid's two-sided verification (the thing that makes text and pans exact) has nothing to verify against. Needs a different warp (forward splat or a model trained for t > 1) and a training round. Treat as research after Phase 2; it is the only route below ~25 ms.

### ProMotion summary

At 120 Hz: the lead halves, the grid is twice as fine (delay options every 8.3 ms), and hitches cost 8.3 ms instead of 16.7. With L1, 30 → 60 output (n = 2 on alternate refreshes) costs the same GPU as at 60 Hz. Filling all 120 Hz (n = 4) triples the warps and the artifact exposure; for games offer it as an option, not the default.

## 3. Artifact diagnosis

Everything in 3.2–3.5 is a hypothesis until the live branch view exists (T1). Each entry says what would confirm it. Colours refer to `debugFlow == 2` in `fg_neural`: dark grey 0.15 = change-mask copy, grey 0.3 = static copy, blue = classic candidate used, magenta = one-sided occluder rule, green = model.

### 3.1 Amplifier common to all of them: every frame is synthetic

Covered in the summary and L1. Additional detail: the model is always run with t = 0.5 (`NeuralFlow.swift:143-144`) and other phases are derived by a 3-step fixed-point iteration on the midpoint field (`Renderer.swift:328-334`), with blend weights `m(1−t)` and `(1−m)t` (line 340). At phases like 0.3/0.8 the output leans on a field defined for a different instant, exactly where the field is least reliable (motion boundaries). The phase also drifts as `delay` adapts, so the error pattern shimmers.

Confirm: log `t` per tick; the HUD already suggests it (`gen ≈ out`).

### 3.2 Blotchy carpet

Large, finely textured floor seen in perspective while the camera moves: a smooth, non-translational motion field over high-frequency texture.

| # | suspected cause | code | confirming sign |
|---|---|---|---|
| C1 | Static rule freezes coincidental matches. A pixel with `cdiff(a0, b0) < 0.01` is treated as static if it is not explained by a dominant translation and **either** its 4 neighbours also match **or any dominant motion exists** (`e < 0.01 || anyGlobal`). On a low-contrast repeating texture moving with a field the 1–4 global translations do not describe, many isolated pixels pass. They are copied from A unmoved, in the middle of moved texture. | `Renderer.swift:288-322`, condition at 305 | grey (0.3) speckle/patches on the carpet in branch view |
| C2 | Unverified one-sided override. `better` accepts a classic candidate of kind 1 or 2 (one side only) whenever the model's two samples differ by `agree ≥ 0.1`. Kind 1/2 scores are `1.0 + 0.001·|v|` with no colour check at all (`evalCand`, lines 102-103); only the fields' self-consistency within `vtol = 6 + 0.1·|v|` px (line 77). On high-contrast fine texture a 1 px model error gives `agree ≥ 0.1`, so pixels flip to A-only or B-only along a block-matching vector. | `Renderer.swift:383-385`, `72-106` | blue patches whose mode-3 colour is magenta/blue (kind 1/2) |
| C3 | Per-pixel engine switching with no spatial coherence. Each pixel independently picks model or classic; neighbours using vectors that differ by a pixel or two produce visible seams on texture. | `Renderer.swift:364-391` | blotch outlines coincide with blue/green boundaries |
| C4 | Classic field aliasing. The luma pyramid starts at 1/8 resolution (`FlowEstimator.swift:107-108`), which flattens or aliases the carpet pattern; "clean" (`kind == 3 && score < 0.03`) is easy to reach with a wrong vector on low-contrast or periodic content, and the dominant-motion shortcut relaxes it to 0.1 (line 382). | `FlowEstimator.swift:219-263`, `Renderer.swift:382` | mode 3 bright green on the carpet while the result is visibly wrong; classic engine alone shows the same patches |
| C5 | Model resolution. 3456×2168 is shrunk to 960×544, i.e. 3.6× horizontally and 3.99× vertically (anisotropic; training crops are never squashed), and the flow is at 240×136: one vector per 14.4 × 15.9 px, bilinearly upsampled. No game footage in training. | `NeuralFlow.swift:39-51`, `Renderer.swift:513-514` | green regions that are smeared rather than patchy; persists with the hybrid disabled |
| C6 | Change-mask fast path. 8×8 blocks with no sampled pixel differing by more than 2/255 are copied from A (`ChangeDetector.swift:33-37`, dilated by `maxGlobal/2 + 16` px, `FlowEstimator.swift:419-421`). Slow motion over low-contrast texture can leave undilated holes. | `Renderer.swift:274-280` | dark grey (0.15) islands inside the moving floor; only at slow camera speeds |

Expected ranking: C1 and C2 first (they are logic hazards, cheap to test by flipping the conditions), then C3/C4, then C5.

### 3.3 Large translucent smeared rectangle on the left

| # | suspected cause | code | confirming sign |
|---|---|---|---|
| B1 | Frame border. Neither `fg_neural` nor `evalCand` checks that the sample positions are inside the frame; the sampler clamps to edge (`Renderer.swift:433-437`). During a horizontal pan, a band as wide as the motion at the trailing edge has no source in one frame; the clamped edge column is stretched across it and blended with the other frame, which reads as a translucent smeared block of full height. Training uses the same clamp (`ml/midframe_ml/warp.py`), so the model was never taught to avoid it. | `Renderer.swift:338-341`, `75-81` | the block's width scales with pan speed, flips side with pan direction, spans the frame height, and disappears when the camera stops |
| B2 | A translucent game UI panel. Pixels are `α·panel + (1−α)·moving scene`: not static by the 0.01 test, not consistent with the background motion either. The warp drags the panel with the scene or blends two misaligned copies. The README lists this limitation. | `Renderer.swift:288`, README "Coarse motion field" | the block coincides with a UI element's rectangle and stays put regardless of pan direction |
| B3 | One-sided occluder rule firing over a large area next to static HUD content. | `Renderer.swift:347-358` | magenta rectangle in branch view |

B1 is cheap to rule in or out and cheap to fix (S2).

### 3.4 Warping around the walking character

- Motion boundary at quarter resolution: flow and mask are bilinearly interpolated across the character's silhouette, so the background next to it is dragged along (halo). `Renderer.swift:327-341`.
- The classic repair only applies where there is a clean two-sided match; limbs deform, so there is none, and the neighbour rings (1.5 / 4 / 10 flow px = 12 / 32 / 80 screen px, `Renderer.swift:117`) pick up background vectors.
- Disocclusion behind the character relies on the model's mask at 1/4 res.
- At 30 fps a walk cycle moves limbs far between frames; the training data is film (motion blur, small motion) plus rigid synthetic objects (`ml/midframe_ml/synthetic.py:144-162`).
- Amplified by 3.1 (non-midpoint phases).

Confirm: the halo region is green (model) in branch view and has intermediate hue in `--show-flow`.

### 3.5 HUD stability

What works: opaque, pixel-identical HUD over a translating background (self-test "HUD text, background panning 60 px": 27 dB, unchanged from classic).

What does not, by construction:
- **Translucent elements** (minimap, date panel backgrounds): they change every frame with the scene behind them, so they fail the `< 0.01` test and are warped with the scene.
- **Animated or pulsing HUD**: same.
- **Anti-aliased edges** over a non-translating background: the edge pixels change; the `anyGlobal` clause helps only when a dominant translation explains the background.
- **No memory**: every pair is decided independently (`Renderer.swift:285-323`), so a HUD pixel can be static in one generated frame and warped in the next.
- Static content is assumed to be in front of dominant motion (README "Layer order"); a 3D scene object that happens not to move between two frames is treated as an overlay.

### 3.6 Cuts, fades and UI transitions

`isCut = changedFraction > 0.5 && !hasDominantMotion` (`Capture.swift:157-158`). A hard cut where phase correlation finds any peak above 0.06 (`GlobalMotion.swift:87`) is interpolated. Fades, flashes, wipes and full-screen menu transitions (Persona has many) have no detection at all; the result is one or more frames of morphing between unrelated images. There is no quality gate behind the cut test: `Session.swift:334-339` generates whenever a flow exists.

## 4. Artifact fixes

### 4.1 Shader and pipeline side

Ordered by expected benefit per effort. All can be iterated offline once dumped frame pairs exist (T2).

| # | fix | where | effort | addresses | risk |
|---|---|---|---|---|---|
| S1 | Cadence-locked pacing (= L1) | `Pacer.swift`, `Session.swift` | 1–2 d | everything, by halving exposure and using t = 0.5 | pacing regressions |
| S2 | Out-of-frame handling: if the A-side sample is outside [0,1] use B only, and vice versa; both outside → nearer frame | `fg_neural` 338-341, `evalCand` 75-81 | 1 h | B1 | none expected |
| S3 | Tighten the static rule: drop `|| anyGlobal` for isolated pixels (require the 4-neighbour patch, or at least 2 of 4 neighbours static) in games mode | `Renderer.swift:305` (and the classic twin at 180) | 2 h + eval | C1 | HUD glyph edges may soften: the self-test HUD scene guards this |
| S4 | Verify one-sided overrides: accept kind 1/2 only if the model's mask agrees it is one-sided (`m < 0.25` or `> 0.75` on the same side) or the candidate's sample matches the model's sample from that side within 0.05 | `Renderer.swift:383-385` | 2 h + eval | C2 | fewer occlusion repairs on the synthetic object scenes |
| S5 | Frame-level quality gate (see 4.3) | new compute pass, `Capture.swift`, `Session.swift:334` | 1 d | 3.6, worst frames of every kind | more holds; needs hysteresis |
| S6 | Per-pixel confidence with spatially smoothed fallback (see 4.3) | new compute pass at flow res + `fg_neural` | 2 d | C3, character halos, B2 | local judder where it falls back |
| S7 | Edge-aware flow upsampling: instead of one bilinear tap, evaluate the 4 surrounding flow texels and keep the one whose two warped colours agree best | `fg_neural` 326-341 | 1 d | 3.4, C5 | +~1 ms warp; texture noise if unconstrained (only apply where the 4 texels differ by > 2 px) |
| S8 | Persistent HUD mask: a low-res accumulation texture counting consecutive pairs in which a block was static while the frame had motion; lock after ~8 pairs, release on change. For translucent panels compare edge structure (sign of a Laplacian) instead of colour | new texture in `FlowEstimator`/`Capture`, sampled in both fragment shaders | 2–3 d | 3.5 | false locks on static scene geometry; release must be fast |
| S9 | Fade / flash detection: large change in mean luma with low motion consistency → hold or cross-fade | `Capture.swift:157` | half a day | 3.6 | low |
| S10 | Spatial coherence for the hybrid choice: decide model-vs-classic per 8×8 block (majority) rather than per pixel | compute pass or shader neighbourhood vote | 1–2 d | C3 | cost; do only if S3/S4 leave seams |

Not proposed: a finer classic pyramid (1/4 base resolution) for games. It quadruples the flow cost (3.5 → ~12 ms GPU per source frame) on a GPU the game needs.

### 4.2 Model side

| # | change | where | GPU cost | notes |
|---|---|---|---|---|
| M0 | Larger model input without retraining. The net is fully convolutional: export the existing checkpoint at 1280×736 and score with `MIDFRAME_MODEL`. | `ml/midframe_ml/export.py --width 1280 --height 736` | none | Answers "is resolution the problem?" before spending GPU hours. Expect ~1.8× the inference time; only viable with L4/L6. |
| M1 | Game fine-tune with real middle frames. | `ml/kaggle/finetune.sh game <folder>` (exists: 14 k steps, 2 h, 60% clips / 40% films, 20% synthetic) | 2 h | Data in 5.1. Installed only if it beats the general model on held-out game clips (`fetch_finetuned.sh`). |
| M2 | Train the way it is deployed: (a) anisotropic squash augmentation (x 0.9–1.1 relative to y); (b) translucent static overlays, α 0.3–0.8 (today's overlays are opaque, `synthetic.py:164-172`); (c) zoom / affine / perspective layers with the exact midpoint rendered from parameters (today only integer translations, `synthetic.py:100-112`, `max_pan = 48`); (d) frame-border samples where content enters or leaves, with loss masked or the target taken from the in-frame side. | `ml/midframe_ml/synthetic.py`, `train.py:263-271` | part of the next run | CPU-testable locally with `--device mps` smoke runs. |
| M3 | Confidence output: a 6th channel trained to predict the per-pixel synthesis error (L1 between `sigmoid(conf)` and a clipped, detached `|out − target|`). Free at inference. | `student.py:50` (head 5 → 6), `train.py:290`, `export.py`, `NeuralFlow.swift:180-204` (shape guard, texture fill) | combine with M1/M2 run | Feeds S5/S6 with a learned signal instead of hand thresholds. Old checkpoints load with the new head channel zero-initialised. |
| M4 | Half-resolution output head (one more decoder level on `e1`). | `student.py` | 2+ runs | Only if M0 shows resolution matters and the latency budget allows. |
| M5 | Bidirectional consistency. | none needed in the model | — | The midpoint fields already give both directions (`flow[0:2]`, `flow[2:4]`); for linear motion they should be opposite. `|fa + fb|` is a free consistency signal for S6 at t = 0.5. |

### 4.3 Quality gating

Two levels, both producing "show a real frame" instead of a bad generated one.

**Per pixel (S6).** Confidence at flow resolution from: `agree` (colour difference of the two warped samples), `|fa + fb|` (M5), disagreement between the model vector and the best clean classic vector, and later the learned channel (M3). Blur it (so fallback regions have soft edges, not blotch outlines), then `mix(nearest real frame, generated, conf)` in the shader. "Nearest" at t = 0.5 should be chosen per frame, not per pixel, to avoid tearing.

**Per frame (S5).** A compute pass (same pattern as `ChangeDetector`, an atomic counter) over the flow-resolution grid counts low-confidence cells among moving cells. If the fraction exceeds a threshold (start at 25%, tune on the game set), mark the pair like a cut (`aux.isCut`-style flag consumed at `Session.swift:334-339`). Hysteresis: two good pairs before generating again, so the output does not flicker between 30 and 60 fps. Count gated pairs in the HUD (`gate %`).

The cost of a gated pair is judder for 33 ms. That is the right trade for cuts, fades and transitions; for sustained low confidence (the model simply cannot do this scene) it degrades to plain 30 fps, which is at least honest.

## 5. Measurement and tooling

### 5.1 Repro data from the game

| # | tool | what it does | where |
|---|---|---|---|
| T1 | `--debug-view flow\|branch\|kind` | Live access to debug modes 2 and 3. Today the session can only pass mode 1 (`Renderer.swift:512`, `debugFlow ? 1 : 0`); modes 2/3 are reachable only from `SelfTest.readback`. | `main.swift` option, `Session.swift:346`, `Renderer.draw` |
| T2 | Dump hotkey / `--dump <dir>` | Writes the current pair (A, B as PNG at native resolution), the generated frame and the mode 1/2/3 views (re-rendered offscreen as `SelfTest.readback` does, `SelfTest.swift:644`), raw neural flow and mask, `t`, global motions, change fraction, and the stats line. | new `Dump.swift`, hook in `Session.tick` |
| T3 | `midframe replay <dir>` | Re-runs flow + model + warp on dumped pairs and writes the result and debug views. Makes shader iteration deterministic and offline. Mostly `Eval.run` (`Eval.swift:80-110`) without the middle frame. | `Eval.swift` |
| T4 | `midframe record <target> --seconds N --out <dir>` | Captures the target at the display rate through the same `Capture` path (duplicates removed by `ChangeDetector`), writes frames with their display times and a `manifest.jsonl` in the triplet format `prepare.py` produces. Two outputs: native-resolution PNG triplets for evaluation, 960-wide JPEG q92 for training. | new, reusing `Capture.swift` |

Ground truth for a 30 fps game: record it at 60 fps and hide every other frame (gap 2 in the manifest: a, real middle, c). Persona 3 Reload runs ~30 fps at the current settings; for recording sessions lower the in-game resolution and effects until it holds 60. Internal resolution does not matter for training (frames are scaled to 960 wide) and matters little for evaluation as long as the window is still fullscreen at 3456 wide.

Record 10–20 minutes covering: walking with camera rotation over textured floors, crowded scenes, battles with effects, menus and transitions, dialogue (static with small motion). Hold out the last 10% of each clip (`prepare.py --val-fraction 0.1`, already the fine-tune default).

Existing switches worth knowing: `FG_SELFTEST_DUMP=<dir>` (PNG dumps including branch and classic-kind views, `SelfTest.swift:54,221-239`), `FG_NEURAL_DEBUG=1` (prints raw model flow at the region centre, `SelfTest.swift:203`), `--show-flow` (mode 1 tint), `MIDFRAME_SHAREABLE=1` (lets a screen recorder see the overlay), `MIDFRAME_MODEL`, `MIDFRAME_UNITS`.

### 5.2 Artifact metrics

Full-frame PSNR (what `Eval.psnr` computes, `Eval.swift:182`) is dominated by static pixels and hides blotches. Add to `midframe eval`:

- **Native-resolution evaluation**: upscale-free triplets from T4 so the model sees the same 3.6× shrink as live. This is the gap noted in the summary.
- **Moving-region PSNR**: only pixels inside the change mask between a and c.
- **Tile tail**: PSNR of the worst 5% of 64×64 tiles per frame (blotch-sensitive).
- **Worse-than-trivial fraction**: share of moving tiles where the generated frame is worse than both cross-fade and nearest-frame repeat. This is the "garbage" indicator and the quantity the gate should drive to zero.
- **HUD error**: maximum absolute error over tiles that are static across a, b and c.
- **Branch statistics**: share of pixels per branch (mask copy / static / classic / occluder / model), per frame. Makes shader changes legible.
- Optional, offline in Python: LPIPS on the sheets.

Baselines today (measured while writing this plan, M1 Pro):

| measurement | value |
|---|---|
| `midframe selftest` | PASS; neural within 0.4 dB of classic on all synthetic scenes |
| model, back to back, 960×544 | median 7.1 ms, p95 9.4 ms |
| neural warp, whole-screen pan, 3456×2168 | median 4.1 ms, p95 6.2 ms |
| pyramid + flow | median 3.5 ms, p95 4.5 ms |
| change detection per delivery | median 0.9 ms |
| `midframe eval` on `ml/runs/compare/test_game_clip` (120 triplets, 960×540, gaps 1 and 2) | classic 32.77, neural 33.25, cross-fade 30.77 dB; neural better on 99% |

The last row is at the model's native size and is not the Persona scenario. No native-resolution game numbers exist yet.

### 5.3 Latency metrics

- **HUD/log breakdown**: `interval`, `ready`, `lead`, `margin` (the four terms of `wanted`), plus the phase `t` histogram and `gen/src` ratio. `Session.updateHUD`, `Stats.swift`.
- **Presented time**: `drawable.addPresentedHandler`, log `presentedTime − targetTimestamp`. Settles the compositor question (1.4) and is required to tune L5.
- **True input-to-photon**: a 20-line test window that flips black/white on key-down, overlaid by Midframe in window mode, filmed at 240 fps with a phone together with the keyboard. Compare with Midframe off, `--mode 1`, and generating. The difference should equal `glass` plus the presented-time offset; if it does not, the HUD number is wrong and that is worth knowing early.
- **Game impact**: the game's own fps counter with Midframe off / passthrough / generating (1.4, GPU contention).

### 5.4 Acceptance targets

Latency, 30 fps source, HUD `glass` cross-checked once with the camera test:

| stage | 60 Hz | 120 Hz |
|---|---|---|
| today | 71–77 ms | not measured (est. ~62) |
| after Phase 1 (L1–L3, current model) | ≤ 52 ms | ≤ 43 ms |
| after Phase 2 (L4–L6) | ≤ 35 ms | ≤ 34 ms |
| holds | < 1 per second in steady state | same |
| recovery after a hitch | back within 5 ms of steady state in ≤ 1 s | same |

Artifacts, on the native-resolution game set (targets are relative because the baseline does not exist yet; fill in the absolute numbers at the end of Phase 0):

- worse-than-trivial tile fraction: halve it in Phase 1, below 2% of moving tiles after Phase 2;
- moving-region PSNR: +1.0 dB from shader fixes, a further +1.0 dB from the game fine-tune;
- HUD error: opaque static tiles reproduced exactly (≥ 45 dB), as in the self-test static scene;
- real frames shown unmodified: `gen/src ≈ 1.0` at 30 → 60;
- no regressions: `selftest` PASS; film eval within 0.15 dB of the README table; anime eval unchanged (anime paths are not touched).

## 6. Roadmap

Effort is for one person. GPU hours refer to the Kaggle quota (6 h/week; the fine-tune notebook is budgeted at 2.0 h).

### Phase 0: this week, no GPU hours

| task | files | effort | verify |
|---|---|---|---|
| 0.1 User-side settings: `--mode 2`, display at 120 Hz; compare with `--engine classic` once for latency | none | minutes | HUD: `gen ≈ src`, lower `delay` |
| 0.2 Delay breakdown, `t` log, presented-time offset in `--log`; rename `capture` | `Session.swift`, `Stats.swift`, `Renderer.swift:466-470` | half a day | the four terms sum to `delay`; margin value known |
| 0.3 `--debug-view branch\|kind` live (T1) | `main.swift`, `Session.swift`, `Renderer.swift` | 2 h | colours match the self-test dumps |
| 0.4 Dump + replay (T2, T3) | new `Dump.swift`, `Eval.swift` | 1 day | a dumped pair replays to the same image |
| 0.5 `(N−1)/N` interval for fixed multipliers (L2); margin decay per second, robust interval for games (L3) | `Pacer.swift`, `Session.swift:308`, `SelfTest.swift:528` | half a day | `--mode 2` delay ≈ 16.7 ms lower with `hold ≈ 0`; hitch recovery ≤ 1 s |
| 0.6 Out-of-frame handling (S2) | `Renderer.swift` | 1 h | self-test PASS; synthetic pan scene border band gone in a dump |
| 0.7 `midframe record` (T4); record the Persona set at 60 fps; native-resolution eval and the new metrics | new, `Eval.swift` | 1–2 days | baseline table filled in for section 5.4 |
| 0.8 Camera latency test once; note the game's own fps with Midframe off / `--mode 1` / generating | test window | 2 h | photon delta ≈ `glass` + presented offset; game fps drop known |

Exit: the artifact hypotheses in section 3 are each marked confirmed or rejected from branch views of dumped Persona frames, and the baseline numbers exist.

### Phase 1: next week, no GPU hours required

| task | files | effort | verify | risk |
|---|---|---|---|---|
| 1.1 Cadence-locked pacing (L1/S1), games only | `Pacer.swift`, `Session.swift` | 1–2 days | `t ∈ {0, 0.5}`, delay 50 ms at 60 Hz / 41.7 at 120 Hz, holds < 1/s over a 10-minute session | sources off the grid: fall back to current pacing |
| 1.2 Static-rule and one-sided-override fixes (S3, S4), whichever section 3 confirmed | `Renderer.swift:305,383-385` (+ classic twins) | 1 day incl. eval | game set: worse-than-trivial fraction down; self-test PASS, especially the HUD and text scenes | regressions on text/HUD: the self-test is the guard |
| 1.3 Frame-level gate with hand-built confidence (S5) and fade detection (S9) | new compute pass, `Capture.swift`, `Session.swift:334` | 1–2 days | transitions and cuts in the recorded set produce no generated frame; `gate %` < 5% during normal play | over-gating: tune on the set, add hysteresis |
| 1.4 `maximumDrawableCount = 2` for games (L7) | `Overlay.swift:45` | 1 h | `out` stays at the refresh rate | none |
| 1.5 M0: export the current checkpoint at 1280×736, score on the native game set | `ml/midframe_ml/export.py`, `MIDFRAME_MODEL` | 2 h | dB and ms table; decides whether M4 is worth pursuing | none |
| 1.6 Prepare the fine-tune data: `DRY_RUN=1 ml/kaggle/finetune.sh game <folder>`; implement M2 synthetic samples and M3 head, smoke-test locally on MPS | `ml/midframe_ml/{synthetic,student,train,export}.py` | 2 days | triplet counts; a 200-step local run trains and exports; `NeuralFlow` loads the 6-channel model | export/shape mismatch: keep the 5-channel path working |

Exit: latency targets for Phase 1 met; artifact fraction halved on the game set.

### Phase 2: weeks 2–4, 2–2.5 GPU h per week

| week | GPU run | hours | decision after |
|---|---|---|---|
| 2 | Run A: game fine-tune from the synthetic-trained general checkpoint, as `finetune.sh game` does today (14 k steps) | 2.0 | install as `Models/MidNet-game` only if it wins on held-out native-resolution game triplets and does not lose more than 0.15 dB on films |
| 3 | Run B: Run A's data plus M2 synthetic samples and the M3 confidence head | 2.0–2.5 | compare A vs B on the game set; check the confidence channel against actual error (rank correlation) |
| 4 | Reserve: rerun the better of A/B longer, or M4 if M0 justified it | ≤ 2.5 | — |

Keep at least 1 h of the weekly quota unspent so a run that overruns does not sit queued (see the note in `ml/README.md`). Use Colab only for ≤ 20-minute smoke tests.

Engineering in parallel:

| task | files | effort | verify | risk |
|---|---|---|---|---|
| 2.1 ANE keep-warm behind a flag (L4) | `Capture.swift`, `NeuralFlow.swift` | 1 day | live `model` ≈ 7–8 ms; power draw noted | collisions; battery |
| 2.2 Deferred render (L5) and deadline-aware engine choice (L6) | `Session.swift`, `Capture.swift:186-196` | 2 days | delay 33.3 ms at 60 Hz with holds < 1/s; presented offset unchanged | missed vsyncs under GPU load |
| 2.3 Per-pixel confidence fallback (S6), using M3's channel when available | new compute pass, `fg_neural` | 2 days | character halo tiles improve on the game set; no visible fallback outlines | local judder |
| 2.4 Edge-aware flow upsampling (S7) | `fg_neural` | 1 day | moving-region PSNR up; warp time < +1 ms | texture noise |
| 2.5 Persistent HUD mask (S8) | `FlowEstimator.swift`/`Capture.swift`, both fragment shaders | 2–3 days | recorded Persona HUD tiles stable frame to frame; no false locks in walking scenes | false locks |

Exit: Phase 2 targets in 5.4.

### Phase 3: only if still needed

- Half-resolution output head (M4), if M0 showed a clear gain and model time allows.
- Extrapolation mode (L8) as an explicit "lowest latency" option.
- Model on the GPU via Core ML or MPSGraph, only if the measurements in L4 show it beats a warm Neural Engine while the game is running.

### Risks across phases

| risk | mitigation |
|---|---|
| Source display times are not on the vsync grid (1.5 hypothesis wrong, or the game is on a different display than the overlay) | 0.2 logs it before 1.1 is built; L2/L3 give most of the latency gain without the grid |
| Shader fixes tuned on one game regress text/HUD/video | every change runs `selftest` and the film eval; games-mode-only conditions where possible |
| Gating turns a bad scene into plain 30 fps | acceptable, and visible in the HUD; the fine-tune is what reduces how often it fires |
| Fine-tune overfits to Persona | 40% film data and 20% synthetic stay in every batch (existing notebook behaviour); add footage from 1–2 other games |
| Midframe's GPU load lowers the game's frame rate | L1 removes one warp per source frame; measure game fps in 0.8 |
| Quota: a run larger than the remaining hours queues indefinitely | one ≤ 2.5 h run per week, checked against the remaining quota before pushing |
