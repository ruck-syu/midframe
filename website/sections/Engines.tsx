'use client'
import { useEffect, useRef, useState } from 'react'
import { Segmented, SimTag } from '@/components/ui'
import { drawArrows } from '@/components/FrameGenDemo'
import { fitCanvas, useActive, useReducedMotion } from '@/lib/hooks'
import { hash, mod } from '@/scenes/draw2d'

type Engine = 'neural' | 'classic'
type View = 'source' | 'field' | 'synth'

const ACCENT = '#A6FFCB'
const FG = '#F4F4F5'

const FACTS: Record<Engine, { k: string; v: string }[]> = {
  neural: [
    { k: 'Model', v: 'MidNet · 2.4 M parameters' },
    { k: 'Runs on', v: 'Apple Neural Engine' },
    { k: 'Model input', v: '960 × 544, fields at ¼ of that' },
    { k: 'Warp', v: 'Full resolution (unless half-res)' },
    { k: 'Alongside', v: 'Classic GPU analysis keeps running' },
    { k: 'Prefers classic for', v: 'Rigid edges, scrolling text, static UI' },
    { k: 'Neural decides', v: 'Deforming, blurred, noisy content' },
  ],
  classic: [
    { k: 'Runs on', v: 'GPU only' },
    { k: 'Global motion', v: 'Phase correlation on 5 tiles, ~0.1 px' },
    { k: 'Local motion', v: 'Coarse-to-fine block matching, 9-tap SAD' },
    { k: 'Search', v: '±6 px at 1/64 scale, on A’s and B’s grids' },
    { k: 'Warp', v: 'Motion-aware, candidate vectors' },
    { k: 'Static UI', v: 'Copied exactly' },
  ],
}

export function Engines() {
  const [engine, setEngine] = useState<Engine>('neural')
  const [view, setView] = useState<View>('field')
  const reduced = useReducedMotion()
  const { ref, active } = useActive<HTMLDivElement>()
  const canvasRef = useRef<HTMLCanvasElement | null>(null)
  const st = useRef({ engine, view, t: 0 })
  st.current.engine = engine
  st.current.view = view

  useEffect(() => {
    if (!active) return
    let id = 0
    let last = -1
    const loop = (now: number) => {
      const dt = last < 0 ? 0 : Math.min(0.1, (now - last) / 1000)
      last = now
      if (!reduced) st.current.t += dt
      const c = canvasRef.current
      if (c) {
        const { w, h, dpr } = fitCanvas(c)
        const g = c.getContext('2d')
        if (g) {
          g.setTransform(dpr, 0, 0, dpr, 0, 0)
          drawEngineView(g, w / dpr, h / dpr, reduced ? 1.3 : st.current.t, st.current.engine, st.current.view)
        }
      }
      if (!reduced) id = requestAnimationFrame(loop)
    }
    id = requestAnimationFrame(loop)
    return () => cancelAnimationFrame(id)
  }, [active, reduced, engine, view])

  return (
    <section aria-labelledby="engines-title" className="border-b border-line">
      <div className="mx-auto max-w-[1400px] px-4 py-24 sm:px-6">
        <div className="flex flex-col gap-8 md:flex-row md:items-end md:justify-between">
          <div className="flex flex-col gap-4">
            <p className="font-mono text-[11px] uppercase tracking-[0.18em] text-muted">Engines</p>
            <h2 id="engines-title" className="text-[clamp(2rem,4.4vw,3.5rem)] font-semibold leading-[1.02] tracking-[-0.035em]">
              Neural and Classic.
            </h2>
            <p className="max-w-lg text-[17px] leading-relaxed text-muted">
              Classic tracks motion on the GPU. Neural, the default, also uses a trained model on the Neural Engine.
            </p>
          </div>
          <div className="flex flex-wrap gap-5">
            <Segmented
              label="Engine"
              value={engine}
              onChange={setEngine}
              accent
              size="sm"
              options={[
                { value: 'neural', label: 'Neural · default' },
                { value: 'classic', label: 'Classic' },
              ]}
            />
            <Segmented
              label="View"
              value={view}
              onChange={setView}
              size="sm"
              options={[
                { value: 'source', label: 'Source' },
                { value: 'field', label: 'Motion field' },
                { value: 'synth', label: 'Synthesized frame' },
              ]}
            />
          </div>
        </div>

        <div ref={ref} className="mt-10 grid gap-6 lg:grid-cols-[1fr_340px]">
          <div className="flex min-w-0 flex-col gap-3">
            <div className="overflow-hidden rounded-md border border-line">
              <canvas
                ref={canvasRef}
                className="block aspect-[16/9] w-full"
                role="img"
                aria-label={`${engine === 'neural' ? 'Neural' : 'Classic'} engine, ${view === 'source' ? 'source frame' : view === 'field' ? 'motion field' : 'synthesized frame'} view.`}
              />
            </div>
            <Legend engine={engine} view={view} />
          </div>
          <div className="flex flex-col gap-6">
            <dl className="divide-y divide-line border-y border-line">
              {FACTS[engine].map((f) => (
                <div key={f.k} className="flex justify-between gap-4 py-2.5">
                  <dt className="font-mono text-[10px] uppercase tracking-[0.12em] text-muted">{f.k}</dt>
                  <dd className="text-right text-[13px] text-fg">{f.v}</dd>
                </div>
              ))}
            </dl>
            <SimTag>Explanatory visualization — not engine output</SimTag>
          </div>
        </div>

        <div className="mt-14 grid gap-6 lg:grid-cols-[1fr_340px]">
          <div className="min-w-0">
            <table className="benchmarks w-full border-collapse text-left text-[13px]">
              <caption className="mb-3 text-left font-mono text-[10px] uppercase tracking-[0.14em] text-muted">
                Measured · <code className="normal-case">midframe eval</code> · PSNR (dB) vs the real middle frame
              </caption>
              <thead>
                <tr className="border-b border-line font-mono text-[10px] uppercase tracking-[0.1em] text-muted">
                  <th className="py-2 pr-4 font-normal">Held-out footage</th>
                  <th className="py-2 pr-4 text-right font-normal">Classic</th>
                  <th className="py-2 pr-4 text-right font-normal">Neural</th>
                  <th className="py-2 pr-4 text-right font-normal">Crossfade</th>
                  <th className="py-2 text-right font-normal">Neural better</th>
                </tr>
              </thead>
              <tbody className="font-mono tnum">
                {[
                  ['Big Buck Bunny (60 fps, end of film)', '25.2', '25.7', '20.8', '98%'],
                  ['Sintel (end, mostly credits)', '19.2', '22.3', '16.9', '100%'],
                  ['Tears of Steel (end, mostly credits)', '25.6', '29.3', '22.4', '98%'],
                  ['Anime fight clips (anime mode)', '26.6', '27.5', '27.9', '79%'],
                ].map((r) => (
                  <tr key={r[0]} className="border-b border-line">
                    <td className="py-2.5 pr-4 font-sans text-fg">{r[0]}</td>
                    <td className="py-2.5 pr-4 text-right text-muted">{r[1]}</td>
                    <td className="py-2.5 pr-4 text-right text-fg">{r[2]}</td>
                    <td className="py-2.5 pr-4 text-right text-muted">{r[3]}</td>
                    <td className="py-2.5 text-right text-muted">{r[4]}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          <p className="text-[13px] leading-relaxed text-muted">
            300 held-out film triplets, from the project README. On anime a plain crossfade still scores highest by PSNR, because PSNR rewards blur over
            a sharp frame in a slightly wrong pose. The neural model was trained on three open films so far.
          </p>
        </div>
      </div>
    </section>
  )
}

function Legend({ engine, view }: { engine: Engine; view: View }) {
  const items: [string, string][] =
    view === 'source'
      ? [
          ['#F4F4F5', 'Static HUD'],
          ['#8C9099', 'Scrolling text'],
          ['#5B606A', 'Panning background'],
          ['#d9a066', 'Deforming cloth'],
        ]
      : view === 'field'
        ? engine === 'neural'
          ? [
              ['#F4F4F5', 'Static — decided exactly'],
              ['#8C9099', 'Clean classic match wins'],
              [ACCENT, 'Model decides'],
            ]
          : [
              ['#F4F4F5', 'Static — copied'],
              ['#8C9099', 'Dominant motion (pan, scroll)'],
              ['#d9a066', 'Block-matched local motion'],
            ]
        : [
            ['#F4F4F5', 'Real frames A, B'],
            [ACCENT, 'Synthesized at t = 0.5'],
          ]
  return (
    <ul className="flex flex-wrap gap-x-5 gap-y-2 font-mono text-[10px] uppercase tracking-[0.1em] text-muted">
      {items.map(([c, l]) => (
        <li key={l} className="flex items-center gap-2">
          <span className="size-2.5 rounded-[2px]" style={{ background: c }} aria-hidden />
          {l}
        </li>
      ))}
    </ul>
  )
}

/* ------------------------------------------------------------------ */

interface Regions {
  hud: { x: number; y: number; w: number; h: number }
  text: { x: number; y: number; w: number; h: number }
  cloth: { x: number; y: number; w: number; h: number }
}

function regions(w: number, h: number): Regions {
  return {
    hud: { x: 0, y: 0, w, h: h * 0.1 },
    text: { x: w * 0.04, y: h * 0.16, w: w * 0.28, h: h * 0.74 },
    cloth: { x: w * 0.58, y: h * 0.22, w: w * 0.3, h: h * 0.5 },
  }
}

function drawContent(g: CanvasRenderingContext2D, w: number, h: number, t: number, alpha = 1) {
  const R = regions(w, h)
  g.globalAlpha = alpha
  // Panning background.
  const pan = t * 40
  g.fillStyle = '#101216'
  g.fillRect(0, 0, w, h)
  const sp = 46
  for (let i = -1; i < w / sp + 2; i++) {
    const idx = i + Math.floor(pan / sp)
    const x = i * sp - mod(pan, sp)
    g.fillStyle = hash(idx) > 0.5 ? '#171a20' : '#13161b'
    g.fillRect(x, R.hud.h, sp - 3, h)
    g.fillStyle = '#262a33'
    g.fillRect(x + 8, h * (0.2 + hash(idx * 3) * 0.7), 14, 4)
  }
  // Scrolling text panel.
  g.save()
  g.beginPath()
  g.rect(R.text.x, R.text.y, R.text.w, R.text.h)
  g.clip()
  g.fillStyle = '#0c0d10'
  g.fillRect(R.text.x, R.text.y, R.text.w, R.text.h)
  const lh = 15
  const scroll = t * 30
  for (let i = -1; i < R.text.h / lh + 2; i++) {
    const idx = i + Math.floor(scroll / lh)
    const y = R.text.y + i * lh - mod(scroll, lh) + 8
    g.fillStyle = '#8C9099'
    g.fillRect(R.text.x + 10, y, (R.text.w - 20) * (0.35 + hash(idx * 5) * 0.6), 5)
  }
  g.restore()
  g.strokeStyle = '#2a2e37'
  g.strokeRect(R.text.x, R.text.y, R.text.w, R.text.h)
  // Deforming cloth.
  const c = R.cloth
  const cols = 14
  const rows = 9
  for (let r = 0; r < rows; r++) {
    for (let k = 0; k < cols; k++) {
      const u = k / cols
      const v = r / rows
      const wave = (u2: number, v2: number) => Math.sin(u2 * 6 - t * 3 + v2 * 2) * 10 * u2
      const x = c.x + u * c.w
      const y = c.y + v * c.h + wave(u, v)
      const x2 = c.x + (u + 1 / cols) * c.w
      const y2 = c.y + v * c.h + wave(u + 1 / cols, v)
      const shade = 0.55 + 0.45 * Math.cos(u * 6 - t * 3 + v * 2)
      g.fillStyle = (r + k) % 2 ? `rgba(217,160,102,${0.5 + shade * 0.5})` : `rgba(170,110,70,${0.5 + shade * 0.5})`
      g.beginPath()
      g.moveTo(x, y)
      g.lineTo(x2, y2)
      g.lineTo(x2, y2 + c.h / rows + 1)
      g.lineTo(x, y + c.h / rows + 1)
      g.closePath()
      g.fill()
    }
  }
  g.fillStyle = '#5B606A'
  g.fillRect(c.x - 4, c.y - 6, 4, c.h + 40)
  // Static HUD.
  g.fillStyle = '#08090B'
  g.fillRect(0, 0, w, R.hud.h)
  g.fillStyle = FG
  g.font = `500 ${Math.max(10, h * 0.035)}px monospace`
  g.textBaseline = 'middle'
  g.fillText('SCORE 002400', 14, R.hud.h / 2)
  g.textAlign = 'right'
  g.fillText('00:42', w - 14, R.hud.h / 2)
  g.textAlign = 'left'
  g.textBaseline = 'alphabetic'
  g.globalAlpha = 1
}

function drawEngineView(g: CanvasRenderingContext2D, w: number, h: number, t: number, engine: Engine, view: View) {
  const R = regions(w, h)
  if (view === 'source') {
    drawContent(g, w, h, t)
    return
  }
  if (view === 'synth') {
    // A and B (white ghosts) with the synthesized midpoint.
    const period = 1.2
    const tA = Math.floor(t / period) * period
    const tB = tA + 0.5
    drawContent(g, w, h, (tA + tB) / 2)
    g.strokeStyle = ACCENT
    g.lineWidth = 1.5
    g.strokeRect(1, 1, w - 2, h - 2)
    // Insets: the two real frames it was made from.
    const s = 0.2
    const iw = w * s
    const ih = h * s
    const insets: [number, string][] = [
      [tA, 'A · REAL'],
      [tB, 'B · REAL'],
    ]
    insets.forEach(([tt, name], i) => {
      const x = w - (iw + 14) * (2 - i)
      const y = h - ih - 14
      g.save()
      g.translate(x, y)
      g.scale(s, s)
      drawContent(g, w, h, tt)
      g.restore()
      g.strokeStyle = FG
      g.lineWidth = 1
      g.strokeRect(x, y, iw, ih)
      g.font = '500 10px monospace'
      g.fillStyle = FG
      g.fillText(name, x, y - 6)
    })
    g.font = '500 10px monospace'
    g.fillStyle = 'rgba(8,9,11,0.75)'
    g.fillRect(10, h - 44, 260, 30)
    g.fillStyle = ACCENT
    g.fillText(engine === 'neural' ? 'SYNTHESIZED · STATIC + CLASSIC + MODEL' : 'SYNTHESIZED · STATIC + GLOBAL + BLOCKS', 18, h - 25)
    g.lineWidth = 1
    return
  }
  // Motion field.
  drawContent(g, w, h, t, 0.35)
  if (engine === 'classic') {
    const cell = Math.max(22, w / 34)
    const arrows = []
    for (let y = cell / 2; y < h; y += cell) {
      for (let x = cell / 2; x < w; x += cell) {
        if (y < R.hud.h) {
          arrows.push({ x, y, dx: 0, dy: 0 })
          continue
        }
        if (inside(x, y, R.text)) {
          arrows.push({ x, y, dx: 0, dy: -12 })
          continue
        }
        if (inside(x, y, R.cloth)) {
          const u = (x - R.cloth.x) / R.cloth.w
          const v = (y - R.cloth.y) / R.cloth.h
          // Block vectors are quantized; show 4 px steps.
          const dy = Math.round((Math.cos(u * 6 - t * 3 + v * 2) * -30 * u) / 4) * 4
          arrows.push({ x, y, dx: 0, dy: Math.max(-16, Math.min(16, dy)) })
          continue
        }
        arrows.push({ x, y, dx: -16, dy: 0 })
      }
    }
    // Grid of blocks.
    g.strokeStyle = 'rgba(255,255,255,0.05)'
    for (let x = 0; x < w; x += cell) {
      g.beginPath()
      g.moveTo(x, 0)
      g.lineTo(x, h)
      g.stroke()
    }
    for (let y = 0; y < h; y += cell) {
      g.beginPath()
      g.moveTo(0, y)
      g.lineTo(w, y)
      g.stroke()
    }
    drawArrows(g, arrows)
    hatch(g, R.hud.x, R.hud.y, R.hud.w, R.hud.h, 'rgba(244,244,245,0.25)')
    g.strokeStyle = '#8C9099'
    g.setLineDash([5, 4])
    g.strokeRect(R.text.x, R.text.y, R.text.w, R.text.h)
    g.setLineDash([])
    g.strokeStyle = '#d9a066'
    g.strokeRect(R.cloth.x - 6, R.cloth.y - 14, R.cloth.w + 12, R.cloth.h + 28)
    return
  }
  // Neural: soft, low-resolution flow field rendered as colour, plus the hybrid decision.
  const q = Math.max(10, w / 64) // ¼-res cells, drawn soft
  for (let y = R.hud.h; y < h; y += q) {
    for (let x = 0; x < w; x += q) {
      let dx = -1
      let dy = 0
      if (inside(x, y, R.text)) {
        dx = 0
        dy = -1
      } else if (inside(x, y, R.cloth, 18)) {
        const u = (x - R.cloth.x) / R.cloth.w
        const v = (y - R.cloth.y) / R.cloth.h
        dx = -0.2
        dy = Math.cos(u * 6 - t * 3 + v * 2) * -1.6 * u
      }
      const hue = ((Math.atan2(dy, dx) * 180) / Math.PI + 360) % 360
      const mag = Math.min(1, Math.hypot(dx, dy))
      g.fillStyle = `hsla(${hue} 55% 55% / ${0.06 + mag * 0.12})`
      g.fillRect(x, y, q + 0.5, q + 0.5)
    }
  }
  // Decision mask.
  hatch(g, R.hud.x, R.hud.y, R.hud.w, R.hud.h, 'rgba(244,244,245,0.3)')
  g.strokeStyle = '#8C9099'
  g.lineWidth = 1.25
  g.strokeRect(R.text.x, R.text.y, R.text.w, R.text.h)
  g.strokeStyle = ACCENT
  g.lineWidth = 1.5
  g.strokeRect(R.cloth.x - 6, R.cloth.y - 14, R.cloth.w + 12, R.cloth.h + 28)
  g.font = '500 10px monospace'
  g.fillStyle = ACCENT
  g.fillText('MODEL DECIDES', R.cloth.x - 6, R.cloth.y - 20)
  g.fillStyle = '#8C9099'
  g.fillText('CLASSIC (SCROLL)', R.text.x, R.text.y - 6)
  g.fillText('CLASSIC (PAN)', w * 0.38, h * 0.85)
  g.lineWidth = 1
}

function inside(x: number, y: number, r: { x: number; y: number; w: number; h: number }, m = 0) {
  return x > r.x - m && x < r.x + r.w + m && y > r.y - m && y < r.y + r.h + m
}

function hatch(g: CanvasRenderingContext2D, x: number, y: number, w: number, h: number, color: string) {
  g.save()
  g.beginPath()
  g.rect(x, y, w, h)
  g.clip()
  g.strokeStyle = color
  for (let i = -h; i < w; i += 8) {
    g.beginPath()
    g.moveTo(x + i, y + h)
    g.lineTo(x + i + h, y)
    g.stroke()
  }
  g.restore()
}
