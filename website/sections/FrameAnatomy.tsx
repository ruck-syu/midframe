'use client'
import { useState } from 'react'
import { Range, Segmented, SimTag } from '@/components/ui'

type AnatomyMode = 'original' | '2x' | '3x' | 'auto'
const SRC = 30

const MODES: { value: AnatomyMode; label: string }[] = [
  { value: 'original', label: 'Original' },
  { value: '2x', label: '2×' },
  { value: '3x', label: '3×' },
  { value: 'auto', label: 'Auto' },
]

function framesFor(mode: AnatomyMode, hz: number) {
  switch (mode) {
    case 'original':
      return 2
    case '2x':
      return 3
    case '3x':
      return 4
    case 'auto':
      return Math.round(hz / SRC) + 1
  }
}

// Object position inside a frame (0..1), at A and at B.
const PA = { x: 0.22, y: 0.7 }
const PB = { x: 0.78, y: 0.32 }

export function FrameAnatomy() {
  const [mode, setMode] = useState<AnatomyMode>('3x')
  const [hz, setHz] = useState(120)
  const [sel, setSel] = useState(1)
  const n = framesFor(mode, hz)
  const selected = Math.min(sel, n - 1)
  const t = selected / (n - 1)
  const generated = selected !== 0 && selected !== n - 1

  // Filmstrip geometry (SVG units).
  const VBW = 1000
  const pad = 40
  const fs = Math.min(150, (VBW - pad * 2 - (n - 1) * 24) / n)
  const gap = n > 1 ? (VBW - pad * 2 - fs * n) / (n - 1) : 0
  const fx = (i: number) => pad + i * (fs + gap)
  const fy = 40
  const obj = (i: number) => {
    const tt = i / (n - 1)
    return { x: fx(i) + (PA.x + (PB.x - PA.x) * tt) * fs, y: fy + (PA.y + (PB.y - PA.y) * tt) * fs }
  }
  const a0 = obj(0)
  const b0 = obj(n - 1)

  return (
    <section id="anatomy" aria-labelledby="anatomy-title" className="relative border-b border-line">
      <div className="mx-auto grid w-full max-w-[1400px] gap-10 px-4 py-20 sm:px-6 lg:grid-cols-[minmax(0,360px)_1fr] lg:gap-16">
        <div className="flex flex-col gap-6">
          <p className="font-mono text-[11px] uppercase tracking-[0.18em] text-muted">Frame anatomy</p>
          <h2 id="anatomy-title" className="text-[clamp(2rem,4.4vw,3.5rem)] font-semibold leading-[1.02] tracking-[-0.035em]">
            Step through a movement.
          </h2>
          <p className="text-[17px] leading-relaxed text-muted">
            Choose a mode, then move the slider to see where the square lands in each frame.
          </p>
          <div className="flex flex-wrap gap-5">
            <Segmented label="Mode" value={mode} options={MODES} onChange={setMode} accent size="sm" />
            {mode === 'auto' && (
              <Segmented
                label="Display"
                value={hz}
                options={[60, 90, 120].map((v) => ({ value: v, label: `${v} Hz` }))}
                onChange={setHz}
                size="sm"
              />
            )}
          </div>
          <Range
            label="Look at a frame"
            value={selected}
            min={0}
            max={n - 1}
            step={1}
            onChange={setSel}
            format={(v) => (v === 0 ? 'Real frame A' : v === n - 1 ? 'Real frame B' : `New frame ${v}`)}
          />
          <dl className="grid grid-cols-3 gap-4 border-t border-line pt-5 font-mono text-[11px] uppercase tracking-[0.1em]">
            <div>
              <dt className="text-muted">Original</dt>
              <dd className="mt-1 text-[15px] text-fg tnum">{SRC} fps</dd>
            </div>
            <div>
              <dt className="text-muted">New frames</dt>
              <dd className="mt-1 text-[15px] text-accent tnum">{n - 2}</dd>
            </div>
            <div>
              <dt className="text-muted">Result</dt>
              <dd className="mt-1 text-[15px] text-fg tnum">{SRC * (n - 1)} fps</dd>
            </div>
          </dl>
          <SimTag>Educational illustration</SimTag>
        </div>

        <div className="min-w-0">
          <svg
            viewBox="0 0 1000 560"
            className="h-auto w-full"
            role="img"
            aria-label={`Frame A, ${n - 2} generated frames, frame B. Inspecting ${selected === 0 ? 'frame A' : selected === n - 1 ? 'frame B' : `generated frame ${selected}`} at t = ${t.toFixed(2)}.`}
          >
            <defs>
              <marker id="arrowW" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">
                <path d="M0 0 10 5 0 10z" fill="#F4F4F5" />
              </marker>
              <marker id="arrowA" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">
                <path d="M0 0 10 5 0 10z" fill="#A6FFCB" />
              </marker>
            </defs>

            {/* Filmstrip */}
            {Array.from({ length: n }, (_, i) => {
              const isReal = i === 0 || i === n - 1
              const o = obj(i)
              const active = i === selected
              return (
                <g key={`${n}-${i}`} onClick={() => setSel(i)} className="cursor-pointer">
                  <rect
                    x={fx(i)}
                    y={fy}
                    width={fs}
                    height={fs}
                    rx={4}
                    fill={active ? (isReal ? 'rgba(244,244,245,0.06)' : 'rgba(166,255,203,0.07)') : '#0B0C0F'}
                    stroke={isReal ? '#F4F4F5' : '#A6FFCB'}
                    strokeWidth={active ? 2 : 1.25}
                  />
                  {/* static HUD element, identical in every frame */}
                  <rect x={fx(i) + 8} y={fy + 8} width={fs * 0.22} height={4} fill="#5B606A" />
                  <rect
                    x={o.x - fs * 0.07}
                    y={o.y - fs * 0.07}
                    width={fs * 0.14}
                    height={fs * 0.14}
                    fill={isReal ? '#F4F4F5' : '#A6FFCB'}
                  />
                  <text
                    x={fx(i)}
                    y={fy + fs + 22}
                    fill={isReal ? '#F4F4F5' : '#A6FFCB'}
                    fontFamily="var(--font-mono)"
                    fontSize="12"
                    letterSpacing="1.5"
                  >
                    {isReal ? `REAL ${i === 0 ? 'A' : 'B'}` : 'NEW'}
                  </text>
                </g>
              )
            })}

            {/* Motion vector across the strip */}
            <line
              x1={a0.x}
              y1={a0.y}
              x2={b0.x}
              y2={b0.y}
              stroke="#F4F4F5"
              strokeWidth="1.25"
              strokeDasharray="4 5"
              markerEnd="url(#arrowW)"
              opacity={0.85}
            />

            {/* Time axis */}
            <line x1={pad} x2={VBW - pad} y1={fy + fs + 62} y2={fy + fs + 62} stroke="#23262D" />
            {Array.from({ length: n }, (_, i) => {
              const isReal = i === 0 || i === n - 1
              const x = fx(i) + fs / 2
              return (
                <circle
                  key={i}
                  cx={x}
                  cy={fy + fs + 62}
                  r={isReal ? 4 : 3.5}
                  fill={isReal ? '#F4F4F5' : 'none'}
                  stroke={isReal ? 'none' : '#A6FFCB'}
                  strokeWidth="1.5"
                />
              )
            })}
            <text x={VBW - pad} y={fy + fs + 84} textAnchor="end" fill="#5B606A" fontFamily="var(--font-mono)" fontSize="11">
              time →
            </text>

            {/* Inspector */}
            <Inspector
              y={fy + fs + 110}
              t={t}
              generated={generated}
              label={selected === 0 ? 'REAL FRAME A' : selected === n - 1 ? 'REAL FRAME B' : `NEW FRAME ${selected} OF ${n - 2}`}
            />
          </svg>
          <p className="sm:hidden text-sm text-muted">
            {generated ? 'Midframe draws the square partway between A and B.' : 'This is one of the two original frames.'}
          </p>
        </div>
      </div>
    </section>
  )
}

function Inspector({ y, t, generated, label }: { y: number; t: number; generated: boolean; label: string }) {
  const size = 560 - y - 10
  const x = 40
  const w = size * 1.6
  const A = { x: x + PA.x * w, y: y + PA.y * size }
  const B = { x: x + PB.x * w, y: y + PB.y * size }
  const P = { x: A.x + (B.x - A.x) * t, y: A.y + (B.y - A.y) * t }
  const box = size * 0.14
  const col = generated ? '#A6FFCB' : '#F4F4F5'
  return (
    <g>
      <rect x={x} y={y} width={w} height={size} rx={4} fill="#0B0C0F" stroke={col} strokeWidth="1.25" />
      <g opacity="0.5">
        {Array.from({ length: 9 }, (_, i) => (
          <line key={`v${i}`} x1={x + (w / 10) * (i + 1)} x2={x + (w / 10) * (i + 1)} y1={y} y2={y + size} stroke="#17191E" />
        ))}
        {Array.from({ length: 5 }, (_, i) => (
          <line key={`h${i}`} y1={y + (size / 6) * (i + 1)} y2={y + (size / 6) * (i + 1)} x1={x} x2={x + w} stroke="#17191E" />
        ))}
      </g>
      <rect x={A.x - box / 2} y={A.y - box / 2} width={box} height={box} fill="none" stroke="#8C9099" strokeDasharray="3 3" />
      <rect x={B.x - box / 2} y={B.y - box / 2} width={box} height={box} fill="none" stroke="#8C9099" strokeDasharray="3 3" />
      <text x={A.x - box / 2} y={A.y + box / 2 + 16} fill="#8C9099" fontFamily="var(--font-mono)" fontSize="11">
        A
      </text>
      <text x={B.x - box / 2} y={B.y - box / 2 - 8} fill="#8C9099" fontFamily="var(--font-mono)" fontSize="11">
        B
      </text>
      <line x1={A.x} y1={A.y} x2={B.x} y2={B.y} stroke="#F4F4F5" strokeWidth="1.25" markerEnd="url(#arrowW)" opacity="0.7" />
      <rect x={P.x - box / 2} y={P.y - box / 2} width={box} height={box} fill={col} />
      <line x1={A.x} y1={A.y} x2={P.x} y2={P.y} stroke={col} strokeWidth="2.5" />
      <text x={x + 12} y={y + 22} fill={col} fontFamily="var(--font-mono)" fontSize="12" letterSpacing="1.5">
        {label}
      </text>

      <foreignObject className="hidden sm:block" x={x + w + 32} y={y + 10} width={1000 - (x + w + 32) - 20} height={size - 20}>
        <div style={{ color: '#8C9099', fontSize: 17, lineHeight: 1.5 }}>
          <p style={{ color: col, fontSize: 19, fontWeight: 600, marginBottom: 10 }}>
            {generated ? 'This frame was never in the original.' : 'A real frame from the original.'}
          </p>
          <p>
            {generated
              ? 'Midframe sees where the square moved between the two real frames and draws it partway along the path.'
              : 'Midframe uses real frames like this one to work out how things are moving.'}
          </p>
        </div>
      </foreignObject>
    </g>
  )
}
