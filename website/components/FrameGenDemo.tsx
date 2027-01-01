'use client'
import { useCallback, useEffect, useId, useRef, useState } from 'react'
import { SimClock } from '@/lib/clock'
import { GEN_MODES, quantize, SOURCE_FPS, targetOutputFps, type GenMode } from '@/lib/framegen'
import { useActive, useReducedMotion } from '@/lib/hooks'
import { useDisplayHz } from '@/lib/refreshRate'
import type { DemoScene, SceneFactory, ViewTime } from '@/scenes/types'
import { Range, Segmented } from './ui'

export interface FrameGenDemoProps {
  scene: SceneFactory
  /** Used if `scene` can't mount (e.g. WebGL unavailable). */
  fallback?: SceneFactory
  defaultSplit?: number
  defaultSourceFps?: number
  defaultMode?: GenMode
  sourceOptions?: readonly number[]
  /** 'split': click/drag anywhere moves the divider. 'scene': only the handle does (scene takes pointer input). */
  pointerMode?: 'split' | 'scene'
  aspect?: string
  className?: string
  viewportClassName?: string
  leftLabel?: string
  rightLabel?: string
  /** Static elements drawn identically over both halves (HUDs, crosshairs, subtitles). */
  overlay?: React.ReactNode
  /** Extra controls rendered in the control bar. */
  extraControls?: (scene: DemoScene | null) => React.ReactNode
  showMotionToggle?: boolean
  ariaLabel: string
}

export function FrameGenDemo({
  scene: sceneFactory,
  fallback,
  defaultSplit = 50,
  defaultSourceFps = 30,
  defaultMode = '3x',
  sourceOptions = SOURCE_FPS,
  pointerMode = 'split',
  aspect = '16 / 9',
  className = '',
  viewportClassName = '',
  leftLabel = 'Original',
  rightLabel = 'Midframe',
  overlay,
  extraControls,
  showMotionToggle = false,
  ariaLabel,
}: FrameGenDemoProps) {
  const reducedMotion = useReducedMotion()
  const { hz: displayHz } = useDisplayHz()

  const [srcFps, setSrcFps] = useState(defaultSourceFps)
  const [mode, setMode] = useState<GenMode>(defaultMode)
  const [speed, setSpeed] = useState(1)
  const [playing, setPlaying] = useState(true)
  const [motionViz, setMotionViz] = useState(false)
  const [fullscreen, setFullscreen] = useState(false)
  const [canFullscreen, setCanFullscreen] = useState(false)
  const [sceneObj, setSceneObj] = useState<DemoScene | null>(null)
  const [failed, setFailed] = useState(false)
  const [usedFallback, setUsedFallback] = useState(false)
  const [split, setSplit] = useState(defaultSplit)

  const rootRef = useRef<HTMLDivElement | null>(null)
  const { ref: viewRef, active } = useActive<HTMLDivElement>()
  const canvasRef = useRef<HTMLCanvasElement | null>(null)
  const vecRef = useRef<HTMLCanvasElement | null>(null)
  const splitId = useId()
  const settingsId = useId()
  const [settings, setSettings] = useState(false)

  const clock = useRef(new SimClock())
  const state = useRef({ srcFps, mode, displayHz, motionViz, split: defaultSplit / 100, dirty: true, size: { w: 1, h: 1, dpr: 1 } })
  state.current.srcFps = srcFps
  state.current.mode = mode
  state.current.displayHz = displayHz
  state.current.motionViz = motionViz

  // Reduced motion: start paused and let the visitor opt in.
  useEffect(() => {
    if (reducedMotion) {
      clock.current.playing = false
      setPlaying(false)
      clock.current.set(1.37)
      state.current.dirty = true
    }
  }, [reducedMotion])

  useEffect(() => {
    clock.current.speed = speed
  }, [speed])

  useEffect(() => {
    state.current.dirty = true
  }, [srcFps, mode, motionViz, displayHz])

  useEffect(() => {
    setCanFullscreen(typeof document !== 'undefined' && !!document.fullscreenEnabled)
    const onFs = () => setFullscreen(document.fullscreenElement === rootRef.current)
    document.addEventListener('fullscreenchange', onFs)
    return () => document.removeEventListener('fullscreenchange', onFs)
  }, [])

  // Create the scene (lazily imported), falling back to a 2D scene if needed.
  useEffect(() => {
    let disposed = false
    let created: DemoScene | null = null
    const canvas = canvasRef.current
    if (!canvas) return
    ;(async () => {
      try {
        const s = await sceneFactory()
        if (disposed) return s.dispose()
        if (s.mount(canvas)) {
          created = s
        } else if (fallback) {
          s.dispose()
          const f = await fallback()
          if (disposed) return f.dispose()
          if (f.mount(canvas)) {
            created = f
            if (!disposed) setUsedFallback(true)
          }
        }
      } catch {
        created = null
      }
      if (disposed) return
      if (!created) {
        setFailed(true)
        return
      }
      const { w, h, dpr } = state.current.size
      created.resize(w, h, dpr)
      state.current.dirty = true
      setSceneObj(created)
    })()
    return () => {
      disposed = true
      created?.dispose()
      setSceneObj(null)
    }
  }, [sceneFactory, fallback])

  // Keep canvas sized to its box.
  useEffect(() => {
    const view = viewRef.current
    if (!view) return
    const ro = new ResizeObserver(() => {
      const w = view.clientWidth
      const h = view.clientHeight
      const dpr = window.devicePixelRatio || 1
      state.current.size = { w, h, dpr }
      sceneObj?.resize(w, h, dpr)
      const vc = vecRef.current
      if (vc) {
        const d = Math.min(dpr, 2)
        vc.width = Math.round(w * d)
        vc.height = Math.round(h * d)
      }
      state.current.dirty = true
    })
    ro.observe(view)
    return () => ro.disconnect()
  }, [sceneObj, viewRef])

  // Scene input binding (games).
  useEffect(() => {
    if (!sceneObj?.bindInput || !viewRef.current) return
    return sceneObj.bindInput(viewRef.current)
  }, [sceneObj, viewRef])

  // The render loop: one requestAnimationFrame while visible.
  useEffect(() => {
    if (!active || !sceneObj) return
    let id = 0
    clock.current.resync()
    const loop = (now: number) => {
      id = requestAnimationFrame(loop)
      const st = state.current
      const c = clock.current
      const dt = c.tick(now)
      if (dt > 0) sceneObj.update?.(c.t, dt)
      if (!c.playing && !st.dirty) return
      st.dirty = false

      const t = c.t
      const src = st.srcFps
      const target = targetOutputFps(st.mode, src, st.displayHz)
      const tSrc = quantize(t, src)
      // Output frames: if the target is at or above what the browser can
      // present, every animation frame is fresh; otherwise quantize to it.
      const tOut = st.mode === 'off' ? tSrc : target >= st.displayHz - 0.5 ? t : quantize(t, target)
      const left: ViewTime = { tCam: tSrc, tContent: tSrc, tRaw: t, generated: false }
      const right: ViewTime = { tCam: tOut, tContent: tSrc, tRaw: t, generated: tOut !== tSrc }
      const { w, h, dpr } = st.size
      sceneObj.render({ left, right, splitPx: st.split * w, w, h, dpr, srcFps: src })

      const vc = vecRef.current
      if (vc && st.motionViz) {
        const vctx = vc.getContext('2d')
        if (vctx) {
          vctx.setTransform(1, 0, 0, 1, 0, 0)
          vctx.clearRect(0, 0, vc.width, vc.height)
          if (sceneObj.vectors) {
            const d = vc.width / Math.max(1, w)
            vctx.setTransform(d, 0, 0, d, 0, 0)
            drawArrows(vctx, sceneObj.vectors(tSrc, tSrc + 1 / src, w, h))
          }
        }
      }
    }
    id = requestAnimationFrame(loop)
    return () => cancelAnimationFrame(id)
  }, [active, sceneObj])

  const setSplitFrac = useCallback(
    (f: number) => {
      const v = Math.max(0, Math.min(1, f))
      state.current.split = v
      state.current.dirty = true
      viewRef.current?.style.setProperty('--split', String(v))
      setSplit(Math.round(v * 100))
    },
    [viewRef],
  )

  useEffect(() => {
    setSplitFrac(defaultSplit / 100)
  }, [defaultSplit, setSplitFrac])

  // Divider dragging.
  const dragging = useRef(false)
  const onPointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
    const target = e.target as HTMLElement
    const onHandle = !!target.closest('[data-split-handle]')
    if (target.closest('button, input, a, label')) return
    if (pointerMode === 'scene' && !onHandle && !usedFallback) return
    const rect = e.currentTarget.getBoundingClientRect()
    dragging.current = true
    e.currentTarget.setPointerCapture(e.pointerId)
    setSplitFrac((e.clientX - rect.left) / rect.width)
    e.preventDefault()
  }
  const onPointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
    if (!dragging.current) return
    const rect = e.currentTarget.getBoundingClientRect()
    setSplitFrac((e.clientX - rect.left) / rect.width)
  }
  const onPointerUp = () => {
    dragging.current = false
  }

  const togglePlay = () => {
    const c = clock.current
    c.playing = !c.playing
    c.resync()
    setPlaying(c.playing)
    state.current.dirty = true
  }
  const reset = () => {
    setSplitFrac(defaultSplit / 100)
    clock.current.reset()
    sceneObj?.resetInput?.()
    state.current.dirty = true
  }
  const toggleFullscreen = async () => {
    const el = rootRef.current
    if (!el) return
    try {
      if (document.fullscreenElement) await document.exitFullscreen()
      else await el.requestFullscreen()
    } catch {
      /* ignore */
    }
  }

  const target = targetOutputFps(mode, srcFps, displayHz)
  const uncapped = mode === 'off' ? srcFps : mode === '2x' ? srcFps * 2 : mode === '3x' ? srcFps * 3 : Math.max(displayHz, srcFps)
  const capped = uncapped > displayHz

  return (
    <div
      ref={rootRef}
      className={`player relative flex flex-col ${fullscreen ? 'h-full w-full' : ''} ${className}`}
      role="group"
      aria-label={ariaLabel}
    >
      <div
        ref={viewRef}
        className={`screen relative w-full overflow-hidden select-none touch-pan-y ${fullscreen ? 'flex-1' : ''} ${viewportClassName}`}
        style={fullscreen ? undefined : { aspectRatio: aspect }}
        onPointerDown={onPointerDown}
        onPointerMove={onPointerMove}
        onPointerUp={onPointerUp}
        onPointerCancel={onPointerUp}
      >
        <canvas ref={canvasRef} className="absolute inset-0 block h-full w-full" aria-hidden />
        <canvas
          ref={vecRef}
          className={`pointer-events-none absolute inset-0 h-full w-full ${motionViz ? '' : 'hidden'}`}
          aria-hidden
        />
        {!usedFallback && overlay}

        {usedFallback && (
          <p className="pointer-events-none absolute left-1/2 top-12 w-max max-w-full -translate-x-1/2 rounded-lg bg-black/70 px-3 py-1 text-center text-xs text-white sm:top-20">
            Showing a movie scene because WebGL is unavailable.
          </p>
        )}
        {failed && (
          <div className="absolute inset-0 grid place-items-center p-6 text-center text-sm text-white">
            This demonstration needs Canvas or WebGL, which isn’t available in this browser.
          </div>
        )}

        <div className="side original" hidden={split < 12}>
          {leftLabel} <span>{srcFps} fps</span>
        </div>
        <div className="side enhanced" hidden={split > 88}>
          {rightLabel} <span>{target} fps</span>
        </div>
        {/* Divider */}
        <div
          className="pointer-events-none absolute inset-y-0 w-[3px] -translate-x-1/2 bg-white shadow-sm"
          style={{ left: 'calc(var(--split, 0.5) * 100%)' }}
          aria-hidden
        />
        <label className="sr-only" htmlFor={splitId}>
          Comparison divider position
        </label>
        <input
          id={splitId}
          type="range"
          min={0}
          max={100}
          step={1}
          value={split}
          onChange={(e) => setSplitFrac(Number(e.target.value) / 100)}
          className="peer sr-only"
          aria-valuetext={`${split}% original, ${100 - split}% Midframe`}
        />
        <div
          data-split-handle
          className="handle absolute top-1/2 z-10 grid size-11 -translate-x-1/2 -translate-y-1/2 cursor-ew-resize place-items-center rounded-full bg-white shadow-lg peer-focus-visible:outline-4 peer-focus-visible:outline-accent"
          style={{ left: 'calc(var(--split, 0.5) * 100%)' }}
          aria-hidden
        >
          <svg width="21" height="14" viewBox="0 0 16 10" fill="none">
            <path d="M5 1 1 5l4 4M11 1l4 4-4 4" stroke="#291c43" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" />
          </svg>
        </div>

        <div className="playback">
          <div className="flex gap-1">
            <IconButton onClick={togglePlay} label={playing ? 'Pause' : 'Play'}>
              {playing ? (
                <svg width="16" height="16" viewBox="0 0 12 12" aria-hidden>
                  <rect x="2" y="1.5" width="2.5" height="9" fill="currentColor" />
                  <rect x="7.5" y="1.5" width="2.5" height="9" fill="currentColor" />
                </svg>
              ) : (
                <svg width="16" height="16" viewBox="0 0 12 12" aria-hidden>
                  <path d="M3 1.5v9l7-4.5z" fill="currentColor" />
                </svg>
              )}
            </IconButton>
            <IconButton onClick={reset} label="Reset">
              <svg width="17" height="17" viewBox="0 0 14 14" fill="none" aria-hidden>
                <path d="M2.5 7a4.5 4.5 0 1 0 1.4-3.3M2.5 1.5v2.8h2.8" stroke="currentColor" strokeWidth="1.4" />
              </svg>
            </IconButton>
          </div>
          <span className="compare-hint">Drag to compare</span>
          <div className="flex gap-1">
            <button
              type="button"
              className="player-button"
              onClick={() => setSettings(!settings)}
              aria-expanded={settings}
              aria-controls={settingsId}
              aria-label="Demo settings"
              title="Demo settings"
            >
              <svg
                width="18"
                height="18"
                viewBox="0 0 20 20"
                fill="none"
                stroke="currentColor"
                strokeWidth="1.8"
                strokeLinecap="round"
                aria-hidden
              >
                <path d="M2 6h3m4 0h9M2 14h9m4 0h3" />
                <circle cx="7" cy="6" r="2" />
                <circle cx="13" cy="14" r="2" />
              </svg>
            </button>
            {canFullscreen && (
              <IconButton onClick={toggleFullscreen} label={fullscreen ? 'Exit fullscreen' : 'Fullscreen comparison'}>
                <svg width="17" height="17" viewBox="0 0 14 14" fill="none" aria-hidden>
                  <path d="M1.5 5V1.5H5M9 1.5h3.5V5M12.5 9v3.5H9M5 12.5H1.5V9" stroke="currentColor" strokeWidth="1.4" />
                </svg>
              </IconButton>
            )}
          </div>
        </div>
      </div>
      <div id={settingsId} hidden={!settings} className="settings">
        <Segmented
          label="Original fps"
          value={srcFps}
          options={sourceOptions.map((v) => ({ value: v, label: String(v) }))}
          onChange={setSrcFps}
        />
        <Segmented label="Extra frames" value={mode} options={GEN_MODES} onChange={setMode} accent />
        <div className="w-36">
          <Range label="Speed" value={speed} min={0.25} max={2} step={0.05} onChange={setSpeed} format={(v) => `${v.toFixed(2)}×`} />
        </div>
        {showMotionToggle && sceneObj?.vectors && (
          <button type="button" onClick={() => setMotionViz(!motionViz)} aria-pressed={motionViz} className="option">
            Motion vectors
          </button>
        )}
        {extraControls?.(sceneObj)}
      </div>
      <p className="simulation">
        {capped ? `Simulation · ${uncapped} fps target, capped at ${displayHz} Hz` : `Simulation · ${displayHz} Hz display`}
      </p>
    </div>
  )
}

function IconButton({ onClick, label, children }: { onClick: () => void; label: string; children: React.ReactNode }) {
  return (
    <button type="button" onClick={onClick} aria-label={label} title={label} className="player-button">
      {children}
    </button>
  )
}

export function drawArrows(ctx: CanvasRenderingContext2D, arrows: { x: number; y: number; dx: number; dy: number }[]) {
  ctx.lineWidth = 1.5
  ctx.lineCap = 'round'
  for (const a of arrows) {
    const len = Math.hypot(a.dx, a.dy)
    if (len < 0.6) {
      ctx.fillStyle = 'rgba(244,244,245,0.35)'
      ctx.fillRect(a.x - 1, a.y - 1, 2, 2)
      continue
    }
    const hue = ((Math.atan2(a.dy, a.dx) * 180) / Math.PI + 360) % 360
    const col = `hsl(${hue} 90% 68%)`
    ctx.strokeStyle = col
    ctx.fillStyle = col
    const ex = a.x + a.dx
    const ey = a.y + a.dy
    ctx.beginPath()
    ctx.moveTo(a.x, a.y)
    ctx.lineTo(ex, ey)
    ctx.stroke()
    const ang = Math.atan2(a.dy, a.dx)
    const hl = Math.min(6, len * 0.45)
    ctx.beginPath()
    ctx.moveTo(ex, ey)
    ctx.lineTo(ex - hl * Math.cos(ang - 0.45), ey - hl * Math.sin(ang - 0.45))
    ctx.lineTo(ex - hl * Math.cos(ang + 0.45), ey - hl * Math.sin(ang + 0.45))
    ctx.closePath()
    ctx.fill()
  }
}
