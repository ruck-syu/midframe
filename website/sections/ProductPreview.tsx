'use client'
import { useEffect, useRef, useState } from 'react'
import { drawArrows } from '@/components/FrameGenDemo'
import { LogoMark } from '@/components/Logo'
import { Switch } from '@/components/ui'
import { generatedFps, illustrativeDelayMs, quantize, targetOutputFps, type GenMode } from '@/lib/framegen'
import { useActive, useLazyMount, useReducedMotion } from '@/lib/hooks'
import { useDisplayHz } from '@/lib/refreshRate'
import { animeScene, filmSceneFull, gameScene } from '@/lib/scenes'
import { site } from '@/lib/site'
import type { DemoScene } from '@/scenes/types'

type Content = 'games' | 'anime' | 'video'
type Tab = 'general' | 'display' | 'shortcuts'

const CONTENT: Record<Content, { title: string; subtitle: string; src: number; file: string; icon: React.ReactNode }> = {
  games: { title: 'Games', subtitle: 'Lowest latency', src: 40, file: 'Arena', icon: <GameIcon /> },
  anime: { title: 'Anime', subtitle: 'Smooth pans', src: 24, file: 'episode-07.mkv', icon: <SparkIcon /> },
  video: { title: 'Movies & Shows', subtitle: 'Steady A/V', src: 24, file: 'coast-road.mov', icon: <FilmIcon /> },
}

const SCENES = { games: gameScene, anime: animeScene, video: filmSceneFull }

export function ProductPreview() {
  const { ref: lazyRef, mounted } = useLazyMount<HTMLDivElement>()
  return (
    <section id="preview" aria-labelledby="product-title" className="preview">
      <div className="shell">
        <div className="grid gap-6 lg:grid-cols-[1fr_auto] lg:items-end">
          <div>
            <h2 id="product-title">Try the menu bar app.</h2>
            <p className="lead">
              Pick a window or your whole display, choose what’s playing and press Start. You can switch Midframe on and off even in a fullscreen game.
            </p>
          </div>
          <Keycaps />
        </div>
        <div ref={lazyRef} className="mt-8">
          {mounted ? <Desktop /> : <div className="aspect-[16/10] w-full rounded-3xl bg-surface" />}
        </div>
        <p className="mt-4 text-sm text-muted">
          This interactive preview uses simulated numbers and never captures your screen.
        </p>
      </div>
    </section>
  )
}

/* -------------------------------------------------------------------------- */

function Keycaps() {
  const [down, setDown] = useState(false)
  const timerRef = useRef<ReturnType<typeof setTimeout> | null>(null)
  useEffect(() => {
    const on = () => {
      if (timerRef.current !== null) clearTimeout(timerRef.current)
      setDown(true)
      timerRef.current = setTimeout(() => {
        timerRef.current = null
        setDown(false)
      }, 220)
    }
    window.addEventListener('midframe:shortcut', on)
    return () => {
      window.removeEventListener('midframe:shortcut', on)
      if (timerRef.current !== null) clearTimeout(timerRef.current)
    }
  }, [])
  return (
    <div className="flex flex-col items-start gap-3 lg:items-end">
      <div className="flex gap-2" aria-label="Shortcut: Control Option F" role="img">
        {site.shortcut.map((k, i) => (
          <kbd
            key={k}
            data-down={down}
            style={{ transitionDelay: down ? `${i * 40}ms` : '0ms' }}
            className="keycap grid size-14 place-items-center rounded-lg bg-surface font-sans text-[22px] text-fg"
          >
            {k}
          </kbd>
        ))}
      </div>
      <p className="text-sm text-muted">Press Control + Option + F to try the shortcut.</p>
    </div>
  )
}

function Desktop() {
  const reduced = useReducedMotion()
  const { hz } = useDisplayHz()
  const [content, setContent] = useState<Content>('anime')
  const [mode, setMode] = useState<GenMode>('auto')
  const [engine, setEngine] = useState<'neural' | 'classic'>('neural')
  const [halfRes, setHalfRes] = useState(false)
  const [targetKind, setTargetKind] = useState<'app' | 'display'>('app')
  const [app, setApp] = useState('Player')
  const [stats, setStats] = useState(true)
  const [motionViz, setMotionViz] = useState(false)
  const [running, setRunning] = useState(false)
  const [busy, setBusy] = useState(false)
  const [tab, setTab] = useState<Tab>('general')
  const [copied, setCopied] = useState(false)

  const src = CONTENT[content].src
  const out = running ? targetOutputFps(mode, src, hz) : src
  const gen = running ? generatedFps(mode, src, hz) : 0
  const steady = content !== 'games'
  const delay = running ? illustrativeDelayMs(mode, src, hz, steady) : 0

  // Changing content or frame rate while running restarts the session.
  const busyTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null)
  const copiedTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null)

  useEffect(() => {
    return () => {
      if (busyTimerRef.current !== null) clearTimeout(busyTimerRef.current)
      if (copiedTimerRef.current !== null) clearTimeout(copiedTimerRef.current)
    }
  }, [])

  const restart = () => {
    if (!running) return
    if (busyTimerRef.current !== null) clearTimeout(busyTimerRef.current)
    setBusy(true)
    busyTimerRef.current = setTimeout(() => {
      busyTimerRef.current = null
      setBusy(false)
    }, 450)
  }
  const toggle = () => {
    if (busyTimerRef.current !== null) clearTimeout(busyTimerRef.current)
    setBusy(true)
    busyTimerRef.current = setTimeout(() => {
      busyTimerRef.current = null
      setBusy(false)
      setRunning((r) => !r)
    }, 350)
  }

  useEffect(() => {
    if (content === 'games') setHalfRes(false)
  }, [content])

  // ⌃⌥F anywhere on the page toggles the preview.
  const toggleRef = useRef(toggle)
  toggleRef.current = toggle
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const target = e.target as HTMLElement | null
      if (
        target &&
        (target.tagName === 'INPUT' ||
          target.tagName === 'TEXTAREA' ||
          target.tagName === 'SELECT' ||
          target.isContentEditable)
      ) {
        return
      }
      if (e.ctrlKey && e.altKey && e.code === 'KeyF') {
        e.preventDefault()
        window.dispatchEvent(new Event('midframe:shortcut'))
        toggleRef.current()
      }
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [])

  const status = busy ? (running ? 'Restarting…' : 'Starting…') : running ? 'Running' : 'Idle'
  const statusColor = busy ? '#f5a524' : running ? '#34c759' : '#8e8e93'

  return (
    <div className="desktop relative overflow-hidden rounded-3xl lg:aspect-[16/10]">
      {/* Menu bar */}
      <div className="flex h-7 items-center justify-between border-b border-white/[0.06] bg-[#1a1c21]/90 px-3 text-[12px] text-fg/90">
        <div className="flex items-center gap-4">
          <span className="font-semibold">{app}</span>
          <span className="hidden text-fg/70 sm:inline">File</span>
          <span className="hidden text-fg/70 sm:inline">View</span>
          <span className="hidden text-fg/70 sm:inline">Window</span>
        </div>
        <div className="flex items-center gap-3">
          <span className="relative grid place-items-center" title="Midframe menu bar item">
            <LogoMark size={15} />
            {running && <span className="absolute -right-1 -top-0.5 size-1.5 rounded-full bg-[#34c759]" aria-hidden />}
          </span>
          <span className="font-mono text-[11px] text-fg/70 tnum">9:41</span>
        </div>
      </div>

      <div className="relative flex flex-col gap-4 p-3 sm:p-5 lg:block lg:h-[calc(100%-1.75rem)] lg:p-0">
        {/* Player window */}
        <PlayerWindow
          key={content}
          content={content}
          app={app}
          running={running && !busy}
          mode={mode}
          src={src}
          hz={hz}
          stats={stats}
          motionViz={motionViz}
          halfRes={halfRes}
          reduced={reduced}
          display={targetKind === 'display'}
          out={out}
          gen={gen}
          delay={delay}
        />

        {/* Settings window — mirrors Sources/Midframe/GUI/SettingsView.swift */}
        <div className="z-10 flex w-full overflow-hidden rounded-[12px] border border-white/10 bg-[#1e1f23] text-[13px] shadow-[0_30px_80px_-20px_rgba(0,0,0,0.8)] lg:absolute lg:bottom-[5%] lg:right-[3%] lg:h-[78%] lg:w-[min(640px,56%)]">
          {/* Sidebar */}
          <div className="hidden w-[188px] shrink-0 flex-col gap-5 border-r border-white/[0.06] bg-[#26272c] px-3.5 pb-4 pt-3 sm:flex">
            <div className="flex gap-1.5" aria-hidden>
              <span className="size-3 rounded-full bg-[#ff5f57]" />
              <span className="size-3 rounded-full bg-[#febc2e]" />
              <span className="size-3 rounded-full bg-[#28c840]" />
            </div>
            <div className="flex items-center gap-2.5 px-1">
              <span className="grid size-9 place-items-center rounded-[10px] bg-[#0a84ff]/20">
                <LogoMark size={18} />
              </span>
              <div>
                <p className="text-[13px] font-bold">Midframe</p>
                <p className="mt-0.5 inline-flex items-center gap-1.5 rounded-full bg-white/[0.06] px-1.5 py-0.5 text-[10px] text-muted" aria-live="polite">
                  <span className="size-1.5 rounded-full" style={{ background: statusColor }} aria-hidden />
                  {status}
                </p>
              </div>
            </div>
            <div role="tablist" aria-label="Settings sections" className="flex flex-col gap-1">
              {(
                [
                  ['general', 'General', '#0a84ff'],
                  ['display', 'HUD & Display', '#5e5ce6'],
                  ['shortcuts', 'Shortcuts', '#ff9f0a'],
                ] as const
              ).map(([id, name, tint]) => (
                <button
                  key={id}
                  id={`preview-tab-${id}`}
                  role="tab"
                  aria-selected={tab === id}
                  aria-controls="preview-tab-panel"
                  onClick={() => setTab(id)}
                  className={`flex items-center gap-2 rounded-[8px] px-2 py-1.5 text-left ${tab === id ? 'bg-white/[0.09] font-semibold' : 'hover:bg-white/[0.04]'}`}
                >
                  <span className="size-5 rounded-[5px]" style={{ background: tint }} aria-hidden />
                  {name}
                </button>
              ))}
            </div>
            <div className="mt-auto flex flex-col gap-2.5 border-t border-white/[0.06] pt-3">
              <div className="px-1">
                <p className="text-[10px] text-muted">Capture target</p>
                <p className="truncate text-[13px] font-medium">{targetKind === 'app' ? app : 'Built-in Display'}</p>
              </div>
              <StartButton running={running} busy={busy} onClick={toggle} />
            </div>
          </div>

          {/* Detail */}
          <div
            id="preview-tab-panel"
            role="tabpanel"
            aria-labelledby={`preview-tab-${tab}`}
            className="min-w-0 flex-1 overflow-y-auto bg-[#1e1f23] p-3 sm:p-5"
          >
            <select
              className="mb-3 rounded-md bg-white/10 p-2 sm:hidden"
              aria-label="Settings section"
              value={tab}
              onChange={(e) => setTab(e.target.value as Tab)}
            >
              <option value="general">General</option>
              <option value="display">HUD &amp; Display</option>
              <option value="shortcuts">Shortcuts</option>
            </select>
            <div className="mb-4 flex items-start justify-between gap-3">
              <div>
                <h3 className="text-[19px] font-bold">{tab === 'general' ? 'General' : tab === 'display' ? 'HUD & Display' : 'Shortcuts'}</h3>
                <p className="text-[12px] text-muted">
                  {tab === 'general'
                    ? 'Choose what Midframe captures and how it generates frames.'
                    : tab === 'display'
                      ? 'Set up the on-screen stats and debug views.'
                      : 'Start and stop frame generation from anywhere.'}
                </p>
              </div>
              <div className="sm:hidden">
                <StartButton running={running} busy={busy} onClick={toggle} compact />
              </div>
            </div>

            {running && !busy && (
              <div className="mb-4 rounded-[12px] border border-white/[0.06] bg-[#0a84ff]/[0.07] p-3" aria-label="Live telemetry (simulated)">
                <div className="flex flex-wrap items-end justify-between gap-3">
                  <p className="font-semibold tnum">
                    <span className="text-[19px]">
                      {src} → {out}
                    </span>{' '}
                    <span className="text-[11px] font-normal text-muted">fps</span>
                  </p>
                  <dl className="flex gap-4 text-[11px]">
                    <Metric k="Latency" v={mode === 'off' ? '—' : `≈${delay} ms`} />
                    <Metric k="Generated" v={`${gen} fps`} />
                    <Metric k="Source" v={`${src} fps`} />
                  </dl>
                </div>
                {steady && mode !== 'off' && (
                  <div className="mt-2.5 flex items-center gap-2 border-t border-white/[0.06] pt-2.5 text-[11px]">
                    <span className="text-[#ff9f0a]" aria-hidden>≋</span>
                    Audio delay <span className="font-semibold tnum">+{delay} ms</span>
                    <button
                      type="button"
                      className="ml-auto rounded-[6px] bg-white/[0.08] px-2 py-0.5 text-[11px] hover:bg-white/[0.14]"
                      onClick={async () => {
                        try {
                          await navigator.clipboard.writeText(String(delay))
                        } catch {
                          /* clipboard may be unavailable */
                        }
                        if (copiedTimerRef.current !== null) clearTimeout(copiedTimerRef.current)
                        setCopied(true)
                        copiedTimerRef.current = setTimeout(() => {
                          copiedTimerRef.current = null
                          setCopied(false)
                        }, 1200)
                      }}
                    >
                      {copied ? 'Copied' : 'Copy'}
                    </button>
                  </div>
                )}
                <p className="mt-2 text-[10px] text-muted">Simulated preview values.</p>
              </div>
            )}

            {tab === 'general' && (
              <div className="flex flex-col gap-4">
                <div>
                  <SectionTitle>Content Mode</SectionTitle>
                  <div className="grid grid-cols-3 gap-2" role="radiogroup" aria-label="Content mode">
                    {(Object.keys(CONTENT) as Content[]).map((c) => (
                      <button
                        key={c}
                        role="radio"
                        aria-checked={content === c}
                        onClick={() => {
                          setContent(c)
                          restart()
                        }}
                        className={`flex flex-col items-start gap-0.5 rounded-[10px] border px-1.5 py-2 text-left transition-colors sm:px-2.5 ${content === c ? 'border-[#0a84ff]/50 bg-[#0a84ff]/15' : 'border-white/[0.06] bg-white/[0.03] hover:bg-white/[0.06]'}`}
                      >
                        <span className="flex w-full items-center justify-between text-[#64a8ff]">
                          {CONTENT[c].icon}
                          {content === c && <span aria-hidden className="text-[10px]">●</span>}
                        </span>
                        <span className="text-[12px] font-semibold leading-tight">{CONTENT[c].title}</span>
                        <span className="text-[10px] text-muted">{CONTENT[c].subtitle}</span>
                      </button>
                    ))}
                  </div>
                </div>

                <Group title="Target">
                  <Row label="Capture">
                    <MacSeg
                      ariaLabel="Capture target"
                      value={targetKind}
                      onChange={setTargetKind}
                      disabled={running}
                      options={[
                        ['app', 'App window'],
                        ['display', 'Whole display'],
                      ]}
                    />
                  </Row>
                  <Row label={targetKind === 'app' ? 'App' : 'Display'}>
                    {targetKind === 'app' ? (
                      <select
                        aria-label="App"
                        value={app}
                        disabled={running}
                        onChange={(e) => setApp(e.target.value)}
                        className="rounded-[6px] border border-white/10 bg-white/[0.06] px-2 py-1 text-[12px] disabled:opacity-50"
                      >
                        <option>Player</option>
                        <option>Arena</option>
                        <option>Browser</option>
                      </select>
                    ) : (
                      <span className="text-[12px] text-muted tnum">Built-in Display · {hz} Hz</span>
                    )}
                  </Row>
                </Group>

                <Group title="Output">
                  <Row label="Frame rate">
                    <MacSeg
                      ariaLabel="Frame rate"
                      value={mode}
                      onChange={(m) => {
                        setMode(m)
                        restart()
                      }}
                      options={[
                        ['off', 'Off'],
                        ['2x', '2×'],
                        ['3x', '3×'],
                        ['auto', 'Auto'],
                      ]}
                    />
                  </Row>
                  <Row label="Engine">
                    <MacSeg
                      ariaLabel="Engine"
                      value={engine}
                      onChange={(e) => {
                        setEngine(e)
                        restart()
                      }}
                      options={[
                        ['neural', 'Neural'],
                        ['classic', 'Classic'],
                      ]}
                    />
                  </Row>
                  <div className="px-3 py-2">
                    <Switch
                      label="Half resolution"
                      hint={content === 'games' ? 'Not available for Games — always native.' : 'Less GPU, softer image.'}
                      checked={halfRes}
                      disabled={content === 'games'}
                      onChange={setHalfRes}
                    />
                  </div>
                </Group>
              </div>
            )}

            {tab === 'display' && (
              <Group title="On-screen">
                <div className="px-3 py-2.5">
                  <Switch label="Stats overlay" hint="Source, output and generated fps, plus latency." checked={stats} onChange={setStats} />
                </div>
                <div className="px-3 py-2.5">
                  <Switch label="Motion visualization" hint="Shows motion direction and magnitude." checked={motionViz} onChange={setMotionViz} />
                </div>
              </Group>
            )}

            {tab === 'shortcuts' && (
              <Group title="Global shortcuts">
                <Row label="Start / stop frame generation">
                  <span className="flex gap-1">
                    {site.shortcut.map((k) => (
                      <kbd key={k} className="grid h-6 min-w-6 place-items-center rounded-[5px] border border-white/10 bg-white/[0.08] px-1 text-[12px]">
                        {k}
                      </kbd>
                    ))}
                  </span>
                </Row>
                <p className="px-3 pb-2.5 text-[11px] text-muted">Works inside fullscreen games without Accessibility permission.</p>
              </Group>
            )}
          </div>
        </div>
      </div>
    </div>
  )
}

function StartButton({ running, busy, onClick, compact }: { running: boolean; busy: boolean; onClick: () => void; compact?: boolean }) {
  return (
    <button
      type="button"
      onClick={onClick}
      disabled={busy}
      className={`flex items-center gap-1.5 rounded-[8px] px-3 py-1.5 text-[13px] font-semibold text-white transition-colors disabled:opacity-70 ${running ? 'bg-[#ff453a] hover:bg-[#ff5a50]' : 'bg-[#0a84ff] hover:bg-[#2b95ff]'} ${compact ? '' : 'w-full'}`}
    >
      <span aria-hidden className="text-[10px]">{running ? '■' : '▶'}</span>
      {running ? 'Stop' : 'Start'}
      {!compact && <span className="ml-auto rounded-[4px] bg-white/20 px-1 py-px font-mono text-[10px] font-medium">⌃⌥F</span>}
    </button>
  )
}

function Metric({ k, v }: { k: string; v: string }) {
  return (
    <div>
      <dt className="text-[10px] text-muted">{k}</dt>
      <dd className="font-semibold tnum">{v}</dd>
    </div>
  )
}

function SectionTitle({ children }: { children: React.ReactNode }) {
  return <p className="mb-1.5 px-1 text-[11px] font-semibold text-muted">{children}</p>
}

function Group({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <div>
      <SectionTitle>{title}</SectionTitle>
      <div className="divide-y divide-white/[0.06] rounded-[10px] border border-white/[0.06] bg-white/[0.03]">{children}</div>
    </div>
  )
}

function Row({ label, children }: { label: string; children: React.ReactNode }) {
  return (
    <div className="flex flex-wrap items-center justify-between gap-2 px-3 py-2">
      <span className="text-[12px]">{label}</span>
      {children}
    </div>
  )
}

function MacSeg<T extends string>({
  ariaLabel,
  value,
  onChange,
  options,
  disabled,
}: {
  ariaLabel: string
  value: T
  onChange: (v: T) => void
  options: [T, string][]
  disabled?: boolean
}) {
  return (
    <div role="radiogroup" aria-label={ariaLabel} className={`inline-flex rounded-[7px] bg-white/[0.07] p-0.5 ${disabled ? 'opacity-50' : ''}`}>
      {options.map(([v, l]) => (
        <button
          key={v}
          type="button"
          role="radio"
          aria-checked={value === v}
          disabled={disabled}
          onClick={() => onChange(v)}
          className={`rounded-[5px] px-2 py-0.5 text-[11px] ${value === v ? 'bg-[#636366] text-white shadow-sm' : 'text-fg/80'}`}
        >
          {l}
        </button>
      ))}
    </div>
  )
}

/* ---------------------------- Player window ----------------------------- */

function PlayerWindow(props: {
  content: Content
  app: string
  running: boolean
  mode: GenMode
  src: number
  hz: number
  stats: boolean
  motionViz: boolean
  halfRes: boolean
  reduced: boolean
  display: boolean
  out: number
  gen: number
  delay: number
}) {
  const { content, app, running, stats, display, src, out, gen, delay, mode } = props
  const propsRef = useRef(props)
  propsRef.current = props
  const { ref, active } = useActive<HTMLDivElement>()
  const canvasRef = useRef<HTMLCanvasElement | null>(null)
  const vecRef = useRef<HTMLCanvasElement | null>(null)
  const [scene, setScene] = useState<DemoScene | null>(null)
  const [usedFallback, setUsedFallback] = useState(false)
  const t = useRef(1.2)

  useEffect(() => {
    let disposed = false
    let s: DemoScene | null = null
    setUsedFallback(false)
    const c = canvasRef.current
    if (!c) return
    ;(async () => {
      let sc = await SCENES[content]()
      if (disposed) return sc.dispose()
      if (!sc.mount(c)) {
        // No WebGL: fall back to the 2D film scene.
        sc.dispose()
        sc = await filmSceneFull()
        if (disposed || !sc.mount(c)) return sc.dispose()
        if (!disposed) setUsedFallback(true)
      }
      s = sc
      setScene(sc)
    })()
    return () => {
      disposed = true
      s?.dispose()
      setScene(null)
    }
  }, [content])

  useEffect(() => {
    if (!active || !scene) return
    let id = 0
    let last = -1
    const loop = (now: number) => {
      const p = propsRef.current
      if (!p.reduced) id = requestAnimationFrame(loop)
      const dt = last < 0 ? 0 : Math.min(0.1, (now - last) / 1000)
      last = now
      if (!p.reduced) {
        t.current += dt
        scene.update?.(t.current, dt)
      }
      const c = canvasRef.current
      const box = ref.current
      if (!c || !box) return
      const w = box.clientWidth
      const h = box.clientHeight
      const scale = p.halfRes ? 0.5 : 1
      if (c.dataset.size !== `${w}x${h}x${scale}`) {
        c.dataset.size = `${w}x${h}x${scale}`
        scene.resize(w, h, (window.devicePixelRatio || 1) * scale)
      }
      const target = targetOutputFps(p.mode, p.src, p.hz)
      const tSrc = quantize(t.current, p.src)
      const tShow = p.running && p.mode !== 'off' ? (target >= p.hz - 0.5 ? t.current : quantize(t.current, target)) : tSrc
      const v = { tCam: tShow, tContent: tSrc, tRaw: t.current, generated: tShow !== tSrc }
      scene.render({ left: v, right: v, splitPx: w, w, h, dpr: window.devicePixelRatio || 1, srcFps: p.src })
      const vc = vecRef.current
      if (vc) {
        const g = vc.getContext('2d')
        if (g) {
          const d = Math.min(2, window.devicePixelRatio || 1)
          if (vc.width !== Math.round(w * d)) {
            vc.width = Math.round(w * d)
            vc.height = Math.round(h * d)
          }
          g.setTransform(1, 0, 0, 1, 0, 0)
          g.clearRect(0, 0, vc.width, vc.height)
          if (p.motionViz && p.running && scene.vectors) {
            g.setTransform(d, 0, 0, d, 0, 0)
            drawArrows(g, scene.vectors(tSrc, tSrc + 1 / p.src, w, h))
          }
        }
      }
    }
    const resize = new ResizeObserver(() => {
      cancelAnimationFrame(id)
      id = requestAnimationFrame(loop)
    })
    if (ref.current) resize.observe(ref.current)
    id = requestAnimationFrame(loop)
    return () => {
      resize.disconnect()
      cancelAnimationFrame(id)
    }
  }, [active, scene, ref])

  return (
    <div
      className={`relative overflow-hidden rounded-[10px] border bg-black shadow-[0_20px_60px_-20px_rgba(0,0,0,0.7)] lg:absolute lg:left-[3%] lg:top-[6%] lg:w-[62%] ${display && running ? 'border-accent/50' : 'border-white/10'}`}
    >
      <div className="flex h-7 items-center gap-2 border-b border-white/[0.06] bg-[#232429] px-3">
        <span className="flex gap-1.5" aria-hidden>
          <span className="size-2.5 rounded-full bg-[#ff5f57]" />
          <span className="size-2.5 rounded-full bg-[#febc2e]" />
          <span className="size-2.5 rounded-full bg-[#28c840]" />
        </span>
        <span className="flex-1 truncate text-center text-[11px] text-muted">
          {app} — {CONTENT[content].file}
        </span>
      </div>
      <div ref={ref} className="relative aspect-[16/9] w-full">
        <canvas ref={canvasRef} className="absolute inset-0 h-full w-full" aria-hidden />
        <canvas ref={vecRef} className="pointer-events-none absolute inset-0 h-full w-full" aria-hidden />
        {usedFallback && (
          <p className="pointer-events-none absolute left-2 top-2 max-w-[calc(100%-8.5rem)] rounded-[6px] bg-black/70 px-2 py-1 text-[10px] leading-tight text-white">
            Showing a movie scene because WebGL is unavailable.
          </p>
        )}
        {stats && (
          <div className="pointer-events-none absolute right-2 top-2 rounded-[6px] bg-black/70 px-2 py-1.5 font-mono text-[10px] leading-[1.5] text-white tnum">
            {running ? (
              <>
                <div>src {src} · out {out}</div>
                <div>gen {gen} · hold 0</div>
                <div>glass {mode === 'off' ? '—' : `≈${delay} ms`}</div>
              </>
            ) : (
              <div className="text-white/60">Midframe idle · {src} fps</div>
            )}
          </div>
        )}
        <div className="pointer-events-none absolute bottom-2 left-2 rounded bg-black/60 px-1.5 py-0.5 font-mono text-[9px] uppercase tracking-[0.1em] text-white/80">
          {running ? (mode === 'off' ? 'Passthrough' : 'Frame generation on') : 'Original'}
        </div>
      </div>
    </div>
  )
}

function GameIcon() {
  return (
    <svg width="16" height="16" viewBox="0 0 16 16" fill="currentColor" aria-hidden>
      <path d="M4.5 4h7A3.5 3.5 0 0 1 15 7.5v1.8a2.2 2.2 0 0 1-3.9 1.4L10 9.5H6l-1.1 1.2A2.2 2.2 0 0 1 1 9.3V7.5A3.5 3.5 0 0 1 4.5 4Zm-.2 2v1.1H3.2v.9h1.1v1.1h.9V8h1.1v-.9H5.2V6h-.9Zm6.8.4a.6.6 0 1 0 0 1.2.6.6 0 0 0 0-1.2Zm1.4 1.3a.6.6 0 1 0 0 1.2.6.6 0 0 0 0-1.2Z" />
    </svg>
  )
}
function SparkIcon() {
  return (
    <svg width="16" height="16" viewBox="0 0 16 16" fill="currentColor" aria-hidden>
      <rect x="1" y="3.5" width="14" height="9.5" rx="1.6" fill="none" stroke="currentColor" strokeWidth="1.4" />
      <path d="M8 5.2 8.8 7.4 11 8.2 8.8 9 8 11.2 7.2 9 5 8.2 7.2 7.4Z" />
    </svg>
  )
}
function FilmIcon() {
  return (
    <svg width="16" height="16" viewBox="0 0 16 16" fill="currentColor" aria-hidden>
      <path d="M2 2.5h12v11H2zM3.2 3.7v1.4h1.4V3.7zm0 3.6v1.4h1.4V7.3zm0 3.6v1.4h1.4v-1.4zm8.2-7.2v1.4h1.4V3.7zm0 3.6v1.4h1.4V7.3zm0 3.6v1.4h1.4v-1.4zM5.8 3.7v8.6h4.4V3.7z" fillRule="evenodd" />
    </svg>
  )
}
