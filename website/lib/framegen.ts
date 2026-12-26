/**
 * Pure timing math shared by every demonstration on the site.
 *
 * The demos never "slow down" one side. Both sides read one simulation clock
 * `t`; the original side samples the scene at source-frame instants
 * (floor(t·fps)/fps) and the generated side samples it at output-frame
 * instants. Generated frames are rendered at their exact in-between time,
 * which is the idealised result interpolation aims for.
 */

export type GenMode = 'off' | '2x' | '3x' | 'auto'

export const GEN_MODES: { value: GenMode; label: string }[] = [
  { value: 'off', label: 'Off' },
  { value: '2x', label: '2×' },
  { value: '3x', label: '3×' },
  { value: 'auto', label: 'Auto' },
]

export const SOURCE_FPS = [24, 30, 40, 60] as const
export const DISPLAY_HZ = [60, 90, 120] as const

export function modeLabel(mode: GenMode): string {
  return GEN_MODES.find((m) => m.value === mode)?.label ?? mode
}

/**
 * Theoretical output frame rate. Midframe presents one frame per display
 * refresh, so 2× and 3× produce at most 2 or 3 distinct images per source
 * frame and never more than the refresh rate. Auto targets a fresh frame on
 * every refresh.
 */
export function targetOutputFps(mode: GenMode, sourceFps: number, displayHz: number): number {
  const src = Math.min(sourceFps, displayHz)
  switch (mode) {
    case 'off':
      return src
    case '2x':
      return Math.min(sourceFps * 2, displayHz)
    case '3x':
      return Math.min(sourceFps * 3, displayHz)
    case 'auto':
      return Math.max(displayHz, src)
  }
}

export function generatedFps(mode: GenMode, sourceFps: number, displayHz: number): number {
  return Math.max(0, targetOutputFps(mode, sourceFps, displayHz) - Math.min(sourceFps, displayHz))
}

/** Start time of the frame interval that contains t. */
export function quantize(t: number, fps: number): number {
  return Math.floor(t * fps + 1e-7) / fps
}

export function frameIndex(t: number, fps: number): number {
  return Math.floor(t * fps + 1e-7)
}

/** Snap a measured refresh interval to a common panel rate. */
const COMMON_HZ = [30, 48, 50, 60, 72, 75, 90, 100, 120, 144, 165, 180, 240]
export function snapHz(hz: number): number {
  let best = COMMON_HZ[0]
  for (const c of COMMON_HZ) if (Math.abs(c - hz) < Math.abs(best - hz)) best = c
  return Math.abs(best - hz) / best < 0.08 ? best : Math.round(hz)
}

/**
 * Illustrative added delay for the product preview. Interpolation needs the
 * next source frame, so output runs about one source interval behind, plus
 * processing and the wait for the next refresh. This is a model for the
 * preview, not a measurement.
 */
export function illustrativeDelayMs(mode: GenMode, sourceFps: number, displayHz: number, steady: boolean): number {
  if (mode === 'off') return 0
  const interval = 1000 / sourceFps
  const vsyncWait = 1000 / displayHz / 2
  const processing = 6
  const margin = steady ? 6 : 2
  return Math.round(interval + processing + vsyncWait + margin)
}
