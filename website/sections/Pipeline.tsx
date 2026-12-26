'use client'
import { useEffect, useRef, useState } from 'react'
import { SimTag } from '@/components/ui'
import { fitCanvas, useActive, useReducedMotion } from '@/lib/hooks'
import { hash, mod } from '@/scenes/draw2d'
import { drawArrows } from '@/components/FrameGenDemo'

const ACCENT = '#A6FFCB'
const FG = '#F4F4F5'
const MUTED = '#8C9099'
const LINE = '#23262D'

interface Stage {
  id: string
  name: string
  body: string
  detail: string
  draw: (g: CanvasRenderingContext2D, w: number, h: number, t: number, opts: { vectors: boolean }) => void
}

const STAGES: Stage[] = [
  {
    id: 'capture',
    name: 'Screen Capture',
    body: 'ScreenCaptureKit streams the chosen window or display. Per-window streams report a frame every refresh, even when nothing changed.',
    detail: 'ScreenCaptureKit · app window or whole display',
    draw: drawCapture,
  },
  {
    id: 'change',
    name: 'Change Detection',
    body: 'A GPU diff recovers the real cadence: repeated frames are dropped, and changed 8×8 blocks are recorded.',
    detail: '8×8 change mask · duplicate frames ignored',
    draw: drawChange,
  },
  {
    id: 'motion',
    name: 'Motion Estimation',
    body: 'Phase correlation on five large tiles finds dominant motion such as pans and scrolling; coarse-to-fine block matching covers local objects.',
    detail: 'Phase correlation (5 tiles) · block matching ±6 px at 1/64',
    draw: drawMotion,
  },
  {
    id: 'synthesis',
    name: 'Frame Synthesis',
    body: 'Pixels are warped along candidate vectors from both neighbouring frames. Static pixels are copied exactly; where only one side agrees, that side is used.',
    detail: 'Motion-aware warp · static pixels copied',
    draw: drawSynthesis,
  },
  {
    id: 'pacing',
    name: 'Display Pacing',
    body: 'Each display refresh picks content time r = vsync − delay, finds the real frames around it and the phase between them.',
    detail: 'CADisplayLink · one frame per refresh',
    draw: drawPacing,
  },
  {
    id: 'overlay',
    name: 'Metal Overlay',
    body: 'The result is presented in a click-through overlay above the source app, so you keep using the app underneath.',
    detail: 'CAMetalLayer · click-through window',
    draw: drawOverlay,
  },
]

export function Pipeline() {
  const [sel, setSel] = useState(0)
  const [vectors, setVectors] = useState(true)
  const reduced = useReducedMotion()
  const { ref, active } = useActive<HTMLDivElement>()
  const flowRef = useRef<HTMLCanvasElement | null>(null)
  const viewRef = useRef<HTMLCanvasElement | null>(null)
  const tabsRef = useRef<(HTMLButtonElement | null)[]>([])
  const st = useRef({ sel, vectors, t: 12 })
  st.current.sel = sel
  st.current.vectors = vectors

  useEffect(() => {
    if (!active) return
    let id = 0
    let last = -1
    const loop = (now: number) => {
      const dt = last < 0 ? 0 : Math.min(0.1, (now - last) / 1000)
      last = now
      if (!reduced) st.current.t += dt
      const t = reduced ? 2.2 : st.current.t
      const fc = flowRef.current
      if (fc) {
        const { w, h, dpr } = fitCanvas(fc)
        const g = fc.getContext('2d')
        if (g) {
          g.setTransform(dpr, 0, 0, dpr, 0, 0)
          drawFlow(g, w / dpr, h / dpr, t, st.current.sel)
        }
      }
      const vc = viewRef.current
      if (vc) {
        const { w, h, dpr } = fitCanvas(vc)
        const g = vc.getContext('2d')
        if (g) {
          g.setTransform(dpr, 0, 0, dpr, 0, 0)
          g.fillStyle = '#0B0C0F'
          g.fillRect(0, 0, w / dpr, h / dpr)
          STAGES[st.current.sel].draw(g, w / dpr, h / dpr, t, { vectors: st.current.vectors })
        }
      }
      if (!reduced) id = requestAnimationFrame(loop)
    }
    id = requestAnimationFrame(loop)
    return () => cancelAnimationFrame(id)
  }, [active, reduced, sel, vectors])

  const onKey = (e: React.KeyboardEvent, i: number) => {
    let n = i
    if (e.key === 'ArrowRight' || e.key === 'ArrowDown') n = (i + 1) % STAGES.length
    else if (e.key === 'ArrowLeft' || e.key === 'ArrowUp') n = (i - 1 + STAGES.length) % STAGES.length
    else if (e.key === 'Home') n = 0
    else if (e.key === 'End') n = STAGES.length - 1
    else return
    e.preventDefault()
    setSel(n)
    tabsRef.current[n]?.focus()
  }

  const s = STAGES[sel]
  return (
    <section id="technology" aria-labelledby="tech-title" className="scroll-mt-14 border-b border-line">
      <div className="mx-auto max-w-[1400px] px-4 pb-10 pt-24 sm:px-6">
        <p className="font-mono text-[11px] uppercase tracking-[0.18em] text-muted">The motion engine</p>
        <h2 id="tech-title" className="mt-4 text-[clamp(2rem,4.4vw,3.5rem)] font-semibold leading-[1.02] tracking-[-0.035em]">
          From the first frame to your screen.
        </h2>
      </div>

      <div ref={ref} className="mx-auto max-w-[1400px] px-4 pb-24 sm:px-6">
        <div className="relative">
          <canvas ref={flowRef} className="pointer-events-none hidden h-16 w-full md:block" aria-hidden />
          <div role="tablist" aria-label="Pipeline stages" className="grid grid-cols-2 gap-px overflow-hidden rounded-md border border-line bg-line sm:grid-cols-3 md:grid-cols-6">
            {STAGES.map((stage, i) => (
              <button
                key={stage.id}
                ref={(el) => {
                  tabsRef.current[i] = el
                }}
                role="tab"
                id={`tab-${stage.id}`}
                aria-selected={i === sel}
                aria-controls="stage-panel"
                tabIndex={i === sel ? 0 : -1}
                onClick={() => setSel(i)}
                onKeyDown={(e) => onKey(e, i)}
                className={`flex flex-col items-start gap-1 px-4 py-3.5 text-left transition-colors ${i === sel ? 'bg-surface' : 'bg-ink hover:bg-surface/60'}`}
              >
                <span className={`font-mono text-[10px] tracking-[0.12em] ${i === sel ? 'text-accent' : 'text-dim'}`}>0{i + 1}</span>
                <span className={`text-[14px] ${i === sel ? 'text-fg' : 'text-muted'}`}>{stage.name}</span>
              </button>
            ))}
          </div>
        </div>

        <div id="stage-panel" role="tabpanel" aria-labelledby={`tab-${s.id}`} className="mt-6 grid gap-6 lg:grid-cols-[1fr_320px]">
          <div className="relative overflow-hidden rounded-md border border-line">
            <canvas ref={viewRef} className="block aspect-[2/1] min-h-[300px] w-full" role="img" aria-label={`${s.name}: ${s.body}`} />
          </div>
          <div className="flex flex-col gap-5">
            <p className="font-mono text-[11px] uppercase tracking-[0.14em] text-accent">{s.detail}</p>
            <h3 className="text-2xl font-semibold tracking-[-0.02em]">{s.name}</h3>
            <p className="text-[15px] leading-relaxed text-muted">{s.body}</p>
            {s.id === 'motion' && (
              <button
                type="button"
                aria-pressed={vectors}
                onClick={() => setVectors((v) => !v)}
                className={`self-start h-8 rounded-md border px-3 font-mono text-[11px] uppercase tracking-[0.1em] transition-colors ${vectors ? 'border-accent/60 text-accent' : 'border-line text-muted hover:text-fg'}`}
              >
                Motion visualization
              </button>
            )}
            <div className="mt-auto flex flex-col gap-2">
              <SimTag>Explanatory animation</SimTag>
              <p className="text-[12px] leading-relaxed text-dim">
                These diagrams illustrate the steps described in the project README.
              </p>
            </div>
          </div>
        </div>
      </div>
    </section>
  )
}

/* ---------------- shared mini content ---------------- */

function stripes(g: CanvasRenderingContext2D, x: number, y: number, w: number, h: number, off: number) {
  g.save()
  g.beginPath()
  g.rect(x, y, w, h)
  g.clip()
  g.fillStyle = '#121419'
  g.fillRect(x, y, w, h)
  const sp = 28
  for (let i = -2; i < w / sp + 3; i++) {
    const xx = x + i * sp - mod(off, sp)
    g.fillStyle = hash(Math.floor(i + Math.floor(off / sp))) > 0.5 ? '#1c1f26' : '#171a20'
    g.fillRect(xx, y, sp - 2, h)
    // small marks so motion is legible
    g.fillStyle = '#2a2e37'
    g.fillRect(xx + 6, y + h * (0.2 + hash(Math.floor(i + Math.floor(off / sp)) * 7) * 0.6), 10, 3)
  }
  g.restore()
}

function hud(g: CanvasRenderingContext2D, x: number, y: number) {
  g.fillStyle = FG
  g.font = '500 11px monospace'
  g.fillText('HUD 128', x + 10, y + 18)
}

function label(g: CanvasRenderingContext2D, text: string, x: number, y: number, color = MUTED, align: CanvasTextAlign = 'left') {
  g.fillStyle = color
  g.font = '500 10px monospace'
  g.textAlign = align
  g.fillText(text.toUpperCase(), x, y)
  g.textAlign = 'left'
}

/* ---------------- flow strip ---------------- */

function drawFlow(g: CanvasRenderingContext2D, w: number, h: number, t: number, sel: number) {
  g.clearRect(0, 0, w, h)
  const n = STAGES.length
  const cx = (i: number) => (w / n) * (i + 0.5)
  const y = h / 2
  g.strokeStyle = LINE
  g.lineWidth = 1
  g.beginPath()
  g.moveTo(0, y)
  g.lineTo(w, y)
  g.stroke()
  for (let i = 0; i < n; i++) {
    g.fillStyle = i === sel ? ACCENT : '#343842'
    g.beginPath()
    g.arc(cx(i), y, i === sel ? 4 : 3, 0, Math.PI * 2)
    g.fill()
  }
  // Tokens: source frames enter every 0.5 s and travel 2 stages/s.
  const speed = w / n / 1.1
  for (let k = Math.floor(t / 0.5) - 14; k <= Math.floor(t / 0.5); k++) {
    const born = k * 0.5
    const x = (t - born) * speed
    if (x < 0 || x > w) continue
    const dup = mod(k, 3) === 2
    const stageX = (i: number) => cx(i)
    if (dup && x > stageX(1)) continue // dropped as a repeat
    const color = dup ? '#5B606A' : FG
    g.strokeStyle = color
    g.strokeRect(x - 6, y - 5, 12, 10)
    // After synthesis, generated tokens trail between real ones.
    if (!dup && x > stageX(3)) {
      const gx = x - speed * 0.25
      if (gx > stageX(3)) {
        g.strokeStyle = ACCENT
        g.strokeRect(gx - 5, y - 4.5, 10, 9)
      }
    }
  }
}

/* ---------------- stage views ---------------- */

function drawCapture(g: CanvasRenderingContext2D, w: number, h: number, t: number) {
  const fw = w * 0.2
  const fh = fw * 0.62
  const y = h * 0.36
  const rate = 1.6 // frames per second (slowed for legibility)
  const base = Math.floor(t * rate)
  for (let k = base - 7; k <= base; k++) {
    const age = t - k / rate
    const x = w * 0.86 - age * rate * (fw + 16)
    if (x < -fw) continue
    const dup = mod(k, 2) === 1
    const contentK = dup ? k - 1 : k
    stripes(g, x, y, fw, fh, contentK * 9)
    g.fillStyle = FG
    g.fillRect(x + fw * 0.2 + mod(contentK * 7, fw * 0.6), y + fh * 0.55, 10, 10)
    g.strokeStyle = dup ? '#5B606A' : FG
    g.lineWidth = 1.25
    g.strokeRect(x, y, fw, fh)
    label(g, `#${String(mod(k, 1000)).padStart(3, '0')}`, x, y - 8, dup ? '#5B606A' : FG)
    if (dup) label(g, 'repeat', x, y + fh + 16, '#5B606A')
  }
  label(g, 'ScreenCaptureKit stream →', 16, 24)
  g.strokeStyle = LINE
  g.strokeRect(w * 0.86 + fw + 8, y - 20, 2, fh + 40)
  label(g, 'Some refreshes repeat a frame', 16, h - 18)
}

function drawChange(g: CanvasRenderingContext2D, w: number, h: number, t: number) {
  const pad = 24
  const fw = w - pad * 2
  const fh = h - pad * 2 - 20
  const x0 = pad
  const y0 = pad + 10
  const rate = 1.5
  const k = Math.floor(t * rate)
  const dup = mod(k, 3) === 2
  const ck = dup ? k - 1 : k
  const objX = (kk: number) => x0 + fw * 0.15 + mod(kk * 46, fw * 0.62)
  g.fillStyle = '#121419'
  g.fillRect(x0, y0, fw, fh)
  // static text lines (unchanged)
  g.fillStyle = '#20242c'
  for (let i = 0; i < 9; i++) g.fillRect(x0 + 18, y0 + 46 + i * 20, fw * (0.3 + hash(i) * 0.25), 6)
  hud(g, x0, y0)
  const prevX = objX(ck - 1)
  const curX = objX(ck)
  const oy = y0 + fh * 0.55
  const size = 34
  g.fillStyle = FG
  g.fillRect(curX, oy, size, size)
  // 8×8 blocks drawn at 16 px for legibility.
  const cell = 16
  if (!dup) {
    g.fillStyle = 'rgba(166,255,203,0.18)'
    g.strokeStyle = 'rgba(166,255,203,0.7)'
    for (const ox of [prevX, curX]) {
      for (let cx = Math.floor((ox - x0) / cell) * cell; cx < ox - x0 + size; cx += cell) {
        for (let cy = Math.floor((oy - y0) / cell) * cell; cy < oy - y0 + size; cy += cell) {
          g.fillRect(x0 + cx, y0 + cy, cell, cell)
          g.strokeRect(x0 + cx + 0.5, y0 + cy + 0.5, cell - 1, cell - 1)
        }
      }
    }
  }
  g.strokeStyle = 'rgba(255,255,255,0.04)'
  for (let x = x0; x < x0 + fw; x += cell) {
    g.beginPath()
    g.moveTo(x, y0)
    g.lineTo(x, y0 + fh)
    g.stroke()
  }
  for (let y = y0; y < y0 + fh; y += cell) {
    g.beginPath()
    g.moveTo(x0, y)
    g.lineTo(x0 + fw, y)
    g.stroke()
  }
  g.strokeStyle = dup ? '#5B606A' : FG
  g.strokeRect(x0, y0, fw, fh)
  if (dup) {
    g.fillStyle = 'rgba(8,9,11,0.6)'
    g.fillRect(x0, y0, fw, fh)
    label(g, 'Identical to previous frame — ignored', x0 + fw / 2, y0 + fh / 2, FG, 'center')
  }
  label(g, `frame #${k}  ${dup ? 'repeat' : 'changed blocks highlighted'}`, x0, y0 - 10, dup ? MUTED : ACCENT)
}

function drawMotion(g: CanvasRenderingContext2D, w: number, h: number, t: number, opts: { vectors: boolean }) {
  const pad = 24
  const x0 = pad
  const y0 = pad + 10
  const fw = w - pad * 2
  const fh = h - pad * 2 - 20
  const pan = t * 46
  stripes(g, x0, y0, fw, fh, pan)
  hud(g, x0, y0)
  const ox = x0 + fw * 0.2 + mod(t * 70, fw * 0.55)
  const oy = y0 + fh * 0.5 + Math.sin(t * 1.5) * fh * 0.15
  g.fillStyle = FG
  g.fillRect(ox, oy, 46, 46)
  g.strokeStyle = FG
  g.strokeRect(x0, y0, fw, fh)
  // Five phase-correlation tiles.
  const tiles = [
    [0.05, 0.08],
    [0.6, 0.08],
    [0.05, 0.56],
    [0.6, 0.56],
    [0.33, 0.32],
  ]
  g.setLineDash([4, 4])
  g.strokeStyle = 'rgba(244,244,245,0.35)'
  for (const [tx, ty] of tiles) g.strokeRect(x0 + tx * fw, y0 + ty * fh, fw * 0.35, fh * 0.36)
  g.setLineDash([])
  if (opts.vectors) {
    const arrows = []
    const step = 32
    const vx = -46 / 3 // global motion per (slowed) frame
    const ovx = 70 / 3
    const ovy = Math.cos(t * 1.5) * 1.5 * fh * 0.15 / 3
    for (let y = y0 + step / 2; y < y0 + fh; y += step) {
      for (let x = x0 + step / 2; x < x0 + fw; x += step) {
        const inObj = x > ox - 4 && x < ox + 50 && y > oy - 4 && y < oy + 50
        const inHud = x < x0 + 90 && y < y0 + 28
        arrows.push(inHud ? { x, y, dx: 0, dy: 0 } : inObj ? { x, y, dx: ovx, dy: ovy } : { x, y, dx: vx, dy: 0 })
      }
    }
    drawArrows(g, arrows)
  }
  label(g, 'Dashed tiles and motion arrows', x0, y0 - 10)
}

function drawSynthesis(g: CanvasRenderingContext2D, w: number, h: number, t: number) {
  const cw = (w - 64) / 3
  const ch = Math.min(h - 90, cw * 0.7)
  const y = (h - ch) / 2 + 6
  const phase = mod(t * 0.35, 1)
  const frames = [
    { x: 16, tt: 0, name: 'A · real', col: FG },
    { x: 32 + cw, tt: phase, name: `New · ${phase.toFixed(2)}`, col: ACCENT },
    { x: 48 + cw * 2, tt: 1, name: 'B · real', col: FG },
  ]
  for (const f of frames) {
    stripes(g, f.x, y, cw, ch, f.tt * 60)
    hud(g, f.x, y)
    const ox = f.x + cw * 0.15 + f.tt * cw * 0.5
    const oy = y + ch * 0.6 - f.tt * ch * 0.25
    g.fillStyle = f.col === ACCENT ? ACCENT : FG
    g.fillRect(ox, oy, 26, 26)
    if (f.col === ACCENT) {
      g.setLineDash([3, 3])
      g.strokeStyle = MUTED
      g.strokeRect(f.x + cw * 0.15, y + ch * 0.6, 26, 26)
      g.strokeRect(f.x + cw * 0.65, y + ch * 0.35, 26, 26)
      g.setLineDash([])
      // Disocclusion band: revealed background behind the object comes from B only.
      g.fillStyle = 'rgba(166,255,203,0.12)'
      g.fillRect(f.x + cw * 0.15, y + ch * 0.6, Math.max(0, ox - (f.x + cw * 0.15)), 26)
    }
    g.strokeStyle = f.col
    g.lineWidth = 1.25
    g.strokeRect(f.x, y, cw, ch)
    label(g, f.name, f.x, y - 10, f.col)
  }
  label(g, 'Shading marks newly visible areas', 16, h - 16)
}

function drawPacing(g: CanvasRenderingContext2D, w: number, h: number, t: number) {
  const x0 = 70
  const x1 = w - 24
  const span = 0.1 // seconds visible
  const src = 30
  const hz = 120
  const now = t * 0.12
  const tx = (time: number) => x0 + ((time - (now - span)) / span) * (x1 - x0)
  const rows = [h * 0.3, h * 0.55, h * 0.8]
  label(g, 'Source', 16, rows[0] + 4)
  label(g, 'Vsync', 16, rows[1] + 4)
  label(g, 'Output', 16, rows[2] + 4)
  g.strokeStyle = LINE
  for (const r of rows) {
    g.beginPath()
    g.moveTo(x0, r)
    g.lineTo(x1, r)
    g.stroke()
  }
  const delay = 1 / src + 0.004
  for (let k = Math.floor((now - span - 0.05) * src); k <= Math.floor(now * src); k++) {
    const x = tx(k / src)
    if (x < x0 || x > x1) continue
    g.fillStyle = FG
    g.beginPath()
    g.arc(x, rows[0], 5, 0, Math.PI * 2)
    g.fill()
  }
  for (let k = Math.floor((now - span) * hz); k <= Math.floor(now * hz); k++) {
    const vt = k / hz
    const x = tx(vt)
    if (x < x0 || x > x1) continue
    g.strokeStyle = '#343842'
    g.beginPath()
    g.moveTo(x, rows[1] - 6)
    g.lineTo(x, rows[1] + 6)
    g.stroke()
    // content time shown at this vsync
    const r = vt - delay
    const phase = mod(r * src, 1)
    const real = phase < 0.02 || phase > 0.98
    g.strokeStyle = real ? FG : ACCENT
    g.fillStyle = real ? FG : 'transparent'
    g.beginPath()
    g.arc(x, rows[2], 4.5, 0, Math.PI * 2)
    if (real) g.fill()
    else g.stroke()
  }
  // Delay bracket from the newest vsync back to its content time.
  const lastV = Math.floor(now * hz) / hz
  const ax = tx(lastV)
  const bx = tx(lastV - delay)
  g.strokeStyle = MUTED
  g.setLineDash([3, 3])
  g.beginPath()
  g.moveTo(ax, rows[2] + 14)
  g.lineTo(bx, rows[2] + 14)
  g.stroke()
  g.setLineDash([])
  label(g, 'Delay', (ax + bx) / 2, rows[2] + 30, MUTED, 'center')
  label(g, 'Refresh time minus delay', x0, 24, ACCENT)
}

function drawOverlay(g: CanvasRenderingContext2D, w: number, h: number, t: number) {
  const cx = w / 2
  const cy = h / 2 + 10
  const lw = Math.min(w * 0.5, 420)
  const lh = lw * 0.55
  const layer = (dy: number, fill: string, stroke: string, name: string, draw?: () => void) => {
    g.save()
    g.translate(cx, cy + dy)
    g.transform(1, -0.28, 1.2, 0.36, 0, 0)
    g.fillStyle = fill
    g.fillRect(-lw / 2, -lh / 2, lw, lh)
    draw?.()
    g.strokeStyle = stroke
    g.lineWidth = 1.25
    g.strokeRect(-lw / 2, -lh / 2, lw, lh)
    g.restore()
    label(g, name, w - 10, cy + dy + 4, stroke, 'right')
  }
  layer(56, '#121419', FG, 'Source app', () => {
    g.save()
    g.beginPath()
    g.rect(-lw / 2, -lh / 2, lw, lh)
    g.clip()
    for (let i = -1; i < 14; i++) {
      g.fillStyle = i % 2 ? '#1b1e25' : '#16191f'
      g.fillRect(-lw / 2 + i * 34 - mod(t * 30, 34), -lh / 2, 32, lh)
    }
    g.restore()
  })
  layer(-46, 'rgba(166,255,203,0.05)', ACCENT, 'Metal overlay', () => {
    g.fillStyle = 'rgba(166,255,203,0.12)'
    g.fillRect(-lw / 2 + 10, -lh / 2 + 10, 70, 14)
  })
  // Cursor clicking through the overlay.
  const p = mod(t * 0.6, 1)
  const px = cx - 30
  const py = cy - 120 + p * 170
  g.strokeStyle = FG
  g.setLineDash([2, 4])
  g.beginPath()
  g.moveTo(px, cy - 120)
  g.lineTo(px, py)
  g.stroke()
  g.setLineDash([])
  g.fillStyle = FG
  g.beginPath()
  g.moveTo(px, py)
  g.lineTo(px, py + 14)
  g.lineTo(px + 4, py + 10)
  g.lineTo(px + 10, py + 10)
  g.closePath()
  g.fill()
  if (p > 0.85) {
    const r = (p - 0.85) * 160
    g.strokeStyle = `rgba(244,244,245,${1 - (p - 0.85) / 0.15})`
    g.beginPath()
    g.ellipse(px, cy + 50, r, r * 0.4, 0, 0, Math.PI * 2)
    g.stroke()
  }
  label(g, 'Clicks pass through the overlay to the app', 16, h - 16)
}
