'use client'
import { useState } from 'react'
import { Segmented } from '@/components/ui'
import { useActive } from '@/lib/hooks'

type Unit = 'GPU' | 'ANE'
interface Item {
  label: string
  ms: number
  max?: number
  unit: Unit
  note?: string
}

const PER_SOURCE: Item[] = [
  { label: 'Global motion + flow', ms: 1.9, unit: 'GPU', note: '≈' },
  { label: 'Shrink for model (Neural)', ms: 1, unit: 'GPU', note: '≈' },
  { label: 'Neural Engine inference', ms: 6, max: 14, unit: 'ANE', note: 'slower when idle between frames' },
]

const PER_OUTPUT: Item[] = [
  { label: 'Classic warp · whole screen panning', ms: 2.5, unit: 'GPU' },
  { label: 'Neural warp · whole screen panning', ms: 3.5, unit: 'GPU', note: '≈' },
  { label: 'Warp · one moving object', ms: 0.9, unit: 'GPU' },
  { label: 'Warp · static content', ms: 0.56, unit: 'GPU', note: '0 when nothing new arrived' },
]

export function Performance() {
  const [src, setSrc] = useState(30)
  const [hz, setHz] = useState(120)
  const { ref, inView } = useActive<HTMLDivElement>('-15% 0px')
  const srcBudget = 1000 / src
  const outBudget = 1000 / hz

  return (
    <section aria-labelledby="perf-title" className="border-b border-line">
      <div ref={ref} className="mx-auto max-w-[1400px] px-4 py-24 sm:px-6">
        <div className="flex flex-col gap-8 md:flex-row md:items-end md:justify-between">
          <div className="flex flex-col gap-4">
            <p className="font-mono text-[11px] uppercase tracking-[0.18em] text-muted">Performance</p>
            <h2 id="perf-title" className="text-[clamp(2rem,4.4vw,3.5rem)] font-semibold leading-[1.02] tracking-[-0.035em]">
              Timing on an M1 Pro.
            </h2>
          </div>
          <div className="flex flex-col gap-1 font-mono text-[11px] uppercase tracking-[0.12em] md:items-end">
            <span className="text-fg">Apple M1 Pro · 3456 × 2168</span>
            <span className="text-muted">From the project’s self-test · other chips not tested</span>
          </div>
        </div>

        <div className="mt-14 grid gap-14 lg:grid-cols-2">
          <Budget
            title="Per source frame"
            caption="Runs once for every real frame that arrives. The model is pipelined with capture: it gets a whole source interval."
            items={PER_SOURCE}
            budget={srcBudget}
            budgetLabel={`${src} fps source interval`}
            inView={inView}
            control={<Segmented label="Source" size="sm" value={src} onChange={setSrc} options={[24, 30, 40, 60].map((v) => ({ value: v, label: `${v}` }))} />}
          />
          <Budget
            title="Per output frame"
            caption="Runs for every frame presented. It has to fit inside one display refresh."
            items={PER_OUTPUT}
            budget={outBudget}
            budgetLabel={`${hz} Hz refresh`}
            inView={inView}
            control={<Segmented label="Display" size="sm" value={hz} onChange={setHz} options={[60, 120].map((v) => ({ value: v, label: `${v} Hz` }))} />}
          />
        </div>

        <div className="mt-16 grid gap-10 border-t border-line pt-10 lg:grid-cols-[1fr_1fr]">
          <div>
            <h3 className="text-[19px] font-semibold tracking-[-0.01em]">Processing time is not latency.</h3>
            <p className="mt-3 max-w-lg text-[15px] leading-relaxed text-muted">
              Interpolation has to wait for the next real frame, so output runs at least one source interval behind, plus capture, processing and
              the wait for the next refresh. The app reports this as <span className="font-mono text-fg">glass</span> latency.
            </p>
          </div>
          <div className="flex flex-col gap-3">
            <p className="font-mono text-[10px] uppercase tracking-[0.14em] text-muted">Lower bound at {src} fps · derived, not measured</p>
            <div className="flex min-h-12 w-full overflow-hidden rounded-[3px] border border-line font-mono text-[10px]">
              <div className="flex items-center bg-surface-2 px-2 text-fg" style={{ width: `${(srcBudget / (srcBudget + 12)) * 100}%` }}>
                ≥ {srcBudget.toFixed(1)} ms waiting for frame B
              </div>
              <div className="flex min-w-[96px] flex-1 items-center border-l border-line px-2 text-muted">+ processing + refresh wait</div>
            </div>
            <dl className="mt-3 grid grid-cols-3 gap-4 font-mono text-[10px] uppercase tracking-[0.1em]">
              <div>
                <dt className="text-muted">GPU use · 2× whole display</dt>
                <dd className="mt-1 text-[15px] text-fg tnum">38%</dd>
              </div>
              <div>
                <dt className="text-muted">Half resolution</dt>
                <dd className="mt-1 text-[15px] text-fg tnum">33%</dd>
              </div>
              <div>
                <dt className="text-muted">Capture + overlay floor</dt>
                <dd className="mt-1 text-[15px] text-fg tnum">≈20 pts</dd>
              </div>
            </dl>
            <p className="text-[12px] text-dim">System GPU utilization on the same M1 Pro. Passthrough costs about the same as the floor — that is WindowServer’s work.</p>
          </div>
        </div>
      </div>
    </section>
  )
}

function Budget({
  title,
  caption,
  items,
  budget,
  budgetLabel,
  inView,
  control,
}: {
  title: string
  caption: string
  items: Item[]
  budget: number
  budgetLabel: string
  inView: boolean
  control: React.ReactNode
}) {
  const scaleMax = Math.max(budget, 15) * 1.08
  const pct = (ms: number) => (ms / scaleMax) * 100
  return (
    <div className="flex flex-col gap-6">
      <div className="flex flex-wrap items-end justify-between gap-4">
        <div>
          <h3 className="text-[19px] font-semibold tracking-[-0.01em]">{title}</h3>
          <p className="mt-1.5 max-w-sm text-[13px] leading-relaxed text-muted">{caption}</p>
        </div>
        {control}
      </div>
      <div className="relative">
        {/* Budget marker */}
        <div className="pointer-events-none absolute inset-y-0 z-10 border-l border-dashed border-accent/70 motion-safe:transition-[left] motion-safe:duration-300" style={{ left: `${pct(budget)}%` }}>
          <span
            className={`absolute -top-5 whitespace-nowrap font-mono text-[10px] uppercase tracking-[0.1em] text-accent tnum ${pct(budget) > 50 ? 'right-1' : 'left-1'}`}
          >
            {budget.toFixed(1)} ms<span className="hidden sm:inline"> · {budgetLabel}</span>
          </span>
        </div>
        <ul className="flex flex-col gap-4 pt-6">
          {items.map((it, i) => (
            <li key={it.label} className="flex flex-col gap-1.5">
              <div className="flex flex-wrap items-baseline gap-x-3 gap-y-1 text-[13px]">
                <span className="text-fg">
                  {it.label}
                  <span className={`ml-2 rounded-[3px] px-1 py-px font-mono text-[9px] tracking-[0.1em] ${it.unit === 'ANE' ? 'bg-accent/15 text-accent' : 'bg-white/[0.07] text-muted'}`}>
                    {it.unit === 'ANE' ? 'NEURAL ENGINE' : 'GPU'}
                  </span>
                </span>
                <span className="font-mono text-accent tnum">
                  {it.note === '≈' ? '≈' : ''}
                  {it.max ? `${it.ms}–${it.max}` : it.ms} ms
                </span>
              </div>
              <div className="relative h-2 w-full rounded-[2px] bg-white/[0.04]">
                <div
                  className={`absolute inset-y-0 left-0 rounded-[2px] ${it.unit === 'ANE' ? 'bg-accent' : 'bg-fg'} motion-safe:transition-[width] motion-safe:duration-700 motion-safe:ease-out`}
                  style={{ width: inView ? `${pct(it.ms)}%` : '0%', transitionDelay: `${i * 80}ms` }}
                />
                {it.max && (
                  <div
                    className="absolute inset-y-0 rounded-[2px] bg-accent/30 motion-safe:transition-[left,width] motion-safe:duration-700"
                    style={{ left: `${pct(it.ms)}%`, width: inView ? `${pct(it.max - it.ms)}%` : '0%', transitionDelay: `${i * 80 + 300}ms` }}
                  />
                )}
              </div>
              {it.note && it.note !== '≈' && <span className="font-mono text-[10px] text-dim">{it.note}</span>}
            </li>
          ))}
        </ul>
      </div>
    </div>
  )
}
