'use client'
import { useState } from 'react'
import { Segmented, SimTag } from '@/components/ui'
import { DISPLAY_HZ, GEN_MODES, SOURCE_FPS, generatedFps, targetOutputFps, type GenMode } from '@/lib/framegen'

const WINDOW = 1 / 6 // seconds shown

type Kind = 'real' | 'gen' | 'repeat'

/** What a display refresh at time v shows. Content time is aligned to vsync (the fixed delay is omitted). */
function outputAt(v: number, prevIndex: number | null, mode: GenMode, src: number) {
  const pos = v * src
  const frame = Math.floor(pos + 1e-9)
  const phase = pos - frame
  const onReal = phase < 1e-6 || phase > 1 - 1e-6
  const k = mode === 'off' ? 1 : mode === '2x' ? 2 : mode === '3x' ? 3 : Infinity
  // Distinct image identifier: source frame + which slot inside it.
  const slot = k === Infinity ? phase : Math.floor(phase * k + 1e-9) / k
  const id = frame + slot
  if (prevIndex !== null && Math.abs(id - prevIndex) < 1e-9) return { id, kind: 'repeat' as Kind }
  return { id, kind: (onReal || slot === 0 ? 'real' : 'gen') as Kind }
}

export function RefreshRate() {
  const [src, setSrc] = useState<number>(24)
  const [hz, setHz] = useState<number>(120)
  const [mode, setMode] = useState<GenMode>('auto')

  const out = targetOutputFps(mode, src, hz)
  const gen = generatedFps(mode, src, hz)

  const VBW = 1000
  const x0 = 110
  const x1 = VBW - 20
  const tx = (t: number) => x0 + (t / WINDOW) * (x1 - x0)
  const rows = { src: 40, vsync: 100, out: 150 }

  const srcDots = []
  for (let k = 0; k <= Math.floor(WINDOW * src + 1e-9); k++) srcDots.push(k / src)
  const vs: { t: number; kind: Kind }[] = []
  let prev: number | null = null
  for (let k = 0; k <= Math.floor(WINDOW * hz + 1e-9); k++) {
    const t = k / hz
    const o = outputAt(t, prev, mode, src)
    prev = o.id
    vs.push({ t, kind: o.kind })
  }
  const fresh = vs.filter((v) => v.kind !== 'repeat').length
  const reals = vs.filter((v) => v.kind === 'real').length

  return (
    <section aria-labelledby="refresh-title" className="border-b border-line">
      <div className="mx-auto max-w-[1400px] px-4 py-24 sm:px-6">
        <div className="grid gap-10 lg:grid-cols-[1fr_auto] lg:items-end">
          <div className="flex flex-col gap-4">
            <p className="font-mono text-[11px] uppercase tracking-[0.18em] text-muted">Refresh-rate matching</p>
            <h2 id="refresh-title" className="text-[clamp(2rem,4.4vw,3.5rem)] font-semibold leading-[1.02] tracking-[-0.035em]">
              Every refresh counts.
            </h2>
            <p className="max-w-md text-[17px] leading-relaxed text-muted">Your screen redraws many times a second. Auto mode aims to give it a new frame every time.</p>
          </div>
          <div className="flex flex-col items-start gap-1 lg:items-end" aria-live="polite">
            <p className="font-mono text-[clamp(3.5rem,11vw,9rem)] font-medium leading-[0.9] tracking-[-0.06em] tnum">
              {src}
              <span className="px-[0.12em] text-dim">→</span>
              <span className="text-accent">{out}</span>
            </p>
            <p className="flex items-center gap-3 font-mono text-[12px] uppercase tracking-[0.16em] text-muted">
              FPS · best case
            </p>
          </div>
        </div>

        <div className="mt-12 flex flex-wrap gap-6">
          <Segmented label="Source" value={src} onChange={setSrc} size="sm" options={SOURCE_FPS.map((v) => ({ value: v, label: `${v} fps` }))} />
          <Segmented label="Display" value={hz} onChange={setHz} size="sm" options={DISPLAY_HZ.map((v) => ({ value: v, label: `${v} Hz` }))} />
          <Segmented label="Mode" value={mode} onChange={setMode} accent size="sm" options={GEN_MODES} />
        </div>

        <div className="tech-grid mt-8 hidden sm:block rounded-md border border-line">
          <svg viewBox={`0 0 ${VBW} 200`} className="block h-auto w-full" role="img" aria-label={`In ${(WINDOW * 1000).toFixed(0)} ms: ${srcDots.length} source frames, ${vs.length} refreshes, ${fresh} fresh output frames of which ${fresh - reals} generated.`}>
            <style>{`
              @media (prefers-reduced-motion: no-preference) {
                .sweep { animation: sweep 4s linear infinite; }
              }
              @keyframes sweep { from { transform: translateX(0) } to { transform: translateX(${x1 - x0}px) } }
            `}</style>
            {(['src', 'vsync', 'out'] as const).map((r) => (
              <g key={r}>
                <text x="16" y={rows[r] + 4} fill="#8C9099" fontFamily="var(--font-mono)" fontSize="11" letterSpacing="1.5">
                  {r === 'src' ? 'ORIGINAL' : r === 'vsync' ? 'SCREEN' : 'MIDFRAME'}
                </text>
                <line x1={x0} x2={x1} y1={rows[r]} y2={rows[r]} stroke="#23262D" />
              </g>
            ))}
            {srcDots.map((t) => (
              <g key={t}>
                <line x1={tx(t)} x2={tx(t)} y1={rows.src} y2={rows.out} stroke="#F4F4F5" strokeOpacity="0.08" />
                <circle cx={tx(t)} cy={rows.src} r="6" fill="#F4F4F5" />
              </g>
            ))}
            {vs.map((v, i) => (
              <g key={i}>
                <line x1={tx(v.t)} x2={tx(v.t)} y1={rows.vsync - 7} y2={rows.vsync + 7} stroke="#5B606A" />
                {v.kind === 'real' && <circle cx={tx(v.t)} cy={rows.out} r="5.5" fill="#F4F4F5" />}
                {v.kind === 'gen' && <circle cx={tx(v.t)} cy={rows.out} r="5" fill="none" stroke="#A6FFCB" strokeWidth="1.8" />}
                {v.kind === 'repeat' && <circle cx={tx(v.t)} cy={rows.out} r="2" fill="#5B606A" />}
              </g>
            ))}
            <line className="sweep" x1={x0} x2={x0} y1={20} y2={170} stroke="#A6FFCB" strokeOpacity="0.5" />
            <text x={x1} y={190} textAnchor="end" fill="#5B606A" fontFamily="var(--font-mono)" fontSize="11">
              {(WINDOW * 1000).toFixed(0)} ms
            </text>
          </svg>
        </div>

        <div className="mt-6 sm:hidden">
          <p className="mb-3 text-sm">What you’d see over {Math.round(WINDOW * 1000)} ms</p>
          <div className="flex h-8 items-center justify-between rounded-xl bg-surface px-2" role="img"
            aria-label={`${vs.length} refreshes, ${reals} original frames, ${fresh - reals} new frames and ${vs.length - fresh} repeats`}>
            {vs.map(({kind}, i) => (
              <span key={i} className={`rounded-full ${kind === 'real' ? 'size-2 bg-fg' : kind === 'gen' ? 'size-2 border border-accent' : 'size-1 bg-dim'}`} />
            ))}
          </div>
        </div>
        <div className="mt-5 flex flex-wrap items-center justify-between gap-4">
          <ul className="flex flex-wrap gap-x-6 gap-y-2 font-mono text-[10px] uppercase tracking-[0.12em] text-muted">
            <li className="flex items-center gap-2"><span className="size-2.5 rounded-full bg-fg" aria-hidden />Original frame</li>
            <li className="flex items-center gap-2"><span className="size-2.5 rounded-full border-[1.5px] border-accent" aria-hidden />New frame</li>
            <li className="flex items-center gap-2"><span className="size-1.5 rounded-full bg-dim" aria-hidden />Repeated</li>
          </ul>
          <dl className="flex gap-8 font-mono text-[11px] uppercase tracking-[0.1em]">
                        <div><dt className="text-muted">New frames</dt><dd className="mt-1 text-[15px] text-accent tnum">{gen} fps</dd></div>
          </dl>
        </div>
        <div className="mt-6 flex flex-wrap items-center gap-3">
          <SimTag>Best case</SimTag>
          <p className="text-[12px] text-dim">
            Best-case numbers. What you actually get depends on the app and your Mac.
          </p>
        </div>
      </div>
    </section>
  )
}
