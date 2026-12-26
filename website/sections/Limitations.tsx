'use client'
import { useState } from 'react'
import { site } from '@/lib/site'
import { Range } from '@/components/ui'

const questions = [
  {
    q: 'What does Midframe do?',
    a: 'Midframe looks at two frames, works out what moved and draws the moments in between. It shows them in a layer over your app. In window mode, that layer stays on top even if you switch apps.',
  },
  {
    q: 'Will it work on my Mac?',
    a: `You’ll need an Apple Silicon Mac running macOS ${site.minMacOS} or later. Midframe asks for Screen Recording permission so it can see the window or display you choose.`,
  },
  {
    q: 'Which games work best?',
    a: 'Try a game that already runs at 40–60 frames a second. Camera movement can look smoother, but your controls won’t respond any faster. For competitive play, the extra delay can get in the way.',
  },
  {
    q: 'How much delay does it add?',
    a: 'Midframe has to wait for the next frame before it can draw one in between. At 30 fps, that’s about 33 milliseconds, plus processing and display time. Check “glass” in the app for the actual delay.',
    delay: true,
  },
  {
    q: 'How do I keep sound in sync?',
    a: 'In Anime or Movies & Shows mode, copy the audio delay Midframe displays into your video player. You can do this in IINA, mpv or VLC. Midframe keeps that delay steady.',
  },
  {
    q: 'Will I see any glitches?',
    a: 'Sometimes. Look for shimmer around objects as they pass in front of each other. Fine details like flying particles and very fast movement can also trip up the effect.',
  },
]

export function Limitations() {
  return (
    <section id="faq" aria-labelledby="limits-title" className="shell grid gap-6 lg:grid-cols-[1fr_1.55fr] lg:gap-16">
      <h2 id="limits-title">Good to know.</h2>
      <div className="min-w-0 border-t border-line">
        {questions.map(({ q, a, delay }) => (
          <details key={q} className="disclosure border-b border-line">
            <summary className="py-5 text-lg font-semibold">{q}</summary>
            <p className="pb-5 pl-[1.35rem] leading-relaxed text-muted">{a}</p>
            {delay && <DelayDiagram />}
          </details>
        ))}
      </div>
    </section>
  )
}

function DelayDiagram() {
  const [src, setSrc] = useState(30)
  const interval = 1000 / src
  const proc = 6 // illustrative processing allowance (ms)
  const span = interval * 3.2
  const VBW = 720
  const x0 = 84
  const x1 = VBW - 30
  const tx = (ms: number) => x0 + (ms / span) * (x1 - x0)
  const shift = interval + proc

  return (
    <div className="technical mb-6 flex flex-col gap-4 rounded-2xl p-4">
      <div className="w-full max-w-xs">
        <Range
          label="Original frame rate"
          value={src}
          min={24}
          max={60}
          step={1}
          onChange={setSrc}
          format={(v) => `${v} fps · ${(1000 / v).toFixed(1)} ms`}
        />
      </div>
      <div className="tech-grid hidden rounded-md border border-line sm:block">
        <svg
          viewBox={`0 0 ${VBW} 260`}
          className="block h-auto w-full"
          role="img"
          aria-label={`At ${src} fps, frame B arrives ${interval.toFixed(1)} ms after A, so output is delayed by at least ${interval.toFixed(1)} ms plus processing.`}
        >
          <style>{`
                @media (prefers-reduced-motion: no-preference) {
                  .lat-play { animation: latplay 5s linear infinite; }
                }
                @keyframes latplay { from { transform: translateX(0) } to { transform: translateX(${x1 - x0}px) } }
              `}</style>
          <defs>
            <marker id="lat-arrow" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
              <path d="M0 0 10 5 0 10z" fill="#8C9099" />
            </marker>
          </defs>
          <text x="16" y="74" fill="#8C9099" fontFamily="var(--font-mono)" fontSize="11" letterSpacing="1.5">
            ARRIVES
          </text>
          <text x="16" y="184" fill="#8C9099" fontFamily="var(--font-mono)" fontSize="11" letterSpacing="1.5">
            SHOWN
          </text>
          <line x1={x0} x2={x1} y1={70} y2={70} stroke="#23262D" />
          <line x1={x0} x2={x1} y1={180} y2={180} stroke="#23262D" />

          {/* Arrivals */}
          {[0, 1, 2].map((k) => (
            <g key={k}>
              <circle cx={tx(k * interval)} cy={70} r="7" fill="#F4F4F5" />
              <text x={tx(k * interval)} y={50} textAnchor="middle" fill="#F4F4F5" fontFamily="var(--font-mono)" fontSize="12">
                {['A', 'B', 'C'][k]}
              </text>
            </g>
          ))}
          {/* The moment the generated frame represents */}
          <circle cx={tx(interval / 2)} cy={70} r="6" fill="none" stroke="#A6FFCB" strokeWidth="1.6" strokeDasharray="2 2" />
          <text x={tx(interval / 2)} y={50} textAnchor="middle" fill="#A6FFCB" fontFamily="var(--font-mono)" fontSize="11">
            A½
          </text>
          {/* B processing window */}
          <rect
            x={tx(interval)}
            y={86}
            width={tx(interval + proc) - tx(interval)}
            height={16}
            fill="#A6FFCB"
            fillOpacity="0.18"
            stroke="#A6FFCB"
            strokeOpacity="0.5"
          />
          <text x={tx(interval + proc) + 8} y={98} fill="#8C9099" fontFamily="var(--font-mono)" fontSize="10">
            estimate + synthesize
          </text>

          {/* Shown */}
          {[
            { t: 0, real: true, l: 'A' },
            { t: interval / 2, real: false, l: 'A½' },
            { t: interval, real: true, l: 'B' },
            { t: interval * 1.5, real: false, l: 'B½' },
          ].map((f) => {
            const sx = tx(f.t + shift)
            if (sx > x1) return null
            return (
              <g key={f.l}>
                <line x1={tx(f.t)} y1={80} x2={sx} y2={170} stroke="#8C9099" strokeOpacity="0.4" markerEnd="url(#lat-arrow)" />
                {f.real ? (
                  <circle cx={sx} cy={180} r="7" fill="#F4F4F5" />
                ) : (
                  <circle cx={sx} cy={180} r="6" fill="none" stroke="#A6FFCB" strokeWidth="1.8" />
                )}
                <text
                  x={sx}
                  y={205}
                  textAnchor="middle"
                  fill={f.real ? '#F4F4F5' : '#A6FFCB'}
                  fontFamily="var(--font-mono)"
                  fontSize="11"
                >
                  {f.l}
                </text>
              </g>
            )
          })}
          {/* Delay bracket */}
          <line x1={tx(0)} x2={tx(shift)} y1={232} y2={232} stroke="#F4F4F5" />
          <line x1={tx(0)} x2={tx(0)} y1={226} y2={238} stroke="#F4F4F5" />
          <line x1={tx(shift)} x2={tx(shift)} y1={226} y2={238} stroke="#F4F4F5" />
          <text x={tx(shift) + 10} y={236} fill="#F4F4F5" fontFamily="var(--font-mono)" fontSize="11">
            ≥ {interval.toFixed(1)} ms + processing
          </text>
          <line className="lat-play" x1={x0} x2={x0} y1={30} y2={210} stroke="#A6FFCB" strokeOpacity="0.45" />
        </svg>
      </div>
      <div className="sm:hidden">
        <div className="flex h-3 overflow-hidden rounded-full" aria-hidden>
          <span className="bg-accent" style={{ width: `${(interval / shift) * 100}%` }} />
          <span className="grow bg-fg" />
        </div>
        <p className="mt-3 text-sm text-accent">{interval.toFixed(1)} ms waiting for the next frame</p>
        <p className="text-sm">+ {proc} ms of example processing time</p>
      </div>
      <p className="text-[12px] text-dim">Simplified illustration. The app shows the real delay while it runs.</p>
    </div>
  )
}
