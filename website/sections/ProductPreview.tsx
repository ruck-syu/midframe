'use client'
import { useEffect, useRef, useState } from 'react'
import { LogoMark } from '@/components/Logo'
import { Switch } from '@/components/ui'
import { generatedFps, illustrativeDelayMs, quantize, targetOutputFps, type GenMode } from '@/lib/framegen'
import { useActive, useLazyMount, useReducedMotion } from '@/lib/hooks'
import { useDisplayHz } from '@/lib/refreshRate'
import { animeScene, filmSceneFull, gameScene } from '@/lib/scenes'
import { site } from '@/lib/site'
import type { DemoScene } from '@/scenes/types'

type Content = 'games' | 'anime' | 'video'
type Tab = 'general' | 'display' | 'shortcuts' | 'about'
type RenderScale = '1.0' | '0.75' | '0.67' | '0.5'
type HUDCorner = 'topLeft' | 'topRight' | 'bottomLeft' | 'bottomRight'
type HUDStyle = 'compact' | 'detailed'
type HDRMode = 'auto' | 'on' | 'off'

const CONTENT: Record<
  Content,
  { title: string; subtitle: string; src: number; file: string; tint: string; icon: React.ReactNode }
> = {
  games: { title: 'Games', subtitle: 'Lowest latency', src: 40, file: 'Arena', tint: '#0a84ff', icon: <GameIcon /> },
  anime: { title: 'Anime', subtitle: 'Smooth pans', src: 24, file: 'episode-07.mkv', tint: '#5e5ce6', icon: <SparkIcon /> },
  video: { title: 'Video', subtitle: 'Steady A/V', src: 24, file: 'coast-road.mov', tint: '#30b0c7', icon: <FilmIcon /> },
}

const RENDER_SCALES: { value: RenderScale; label: string }[] = [
  { value: '1.0', label: 'Native (100%)' },
  { value: '0.75', label: 'Quality (75%)' },
  { value: '0.67', label: 'Performance (67%)' },
  { value: '0.5', label: 'Half (50%)' },
]

const TABS: { id: Tab; name: string; subtitle: string; tint: string; icon: React.ReactNode }[] = [
  {
    id: 'general',
    name: 'General',
    subtitle: 'Choose what Midframe captures and how it generates frames.',
    tint: '#0a84ff',
    icon: <SlidersIcon />,
  },
  {
    id: 'display',
    name: 'HUD & Display',
    subtitle: 'Set up the on-screen HUD and HDR output.',
    tint: '#5e5ce6',
    icon: <DisplayIcon />,
  },
  {
    id: 'shortcuts',
    name: 'Shortcuts',
    subtitle: 'Set global shortcuts for frame generation, the HUD, and frame dumps.',
    tint: '#ff9f0a',
    icon: <KeyboardIcon />,
  },
  {
    id: 'about',
    name: 'About',
    subtitle: 'Frame generation for games, anime and video on Apple silicon.',
    tint: '#30b0c7',
    icon: <InfoIcon />,
  },
]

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
  const [content, setContent] = useState<Content>('video')
  const [mode, setMode] = useState<GenMode>('3x')
  const [renderScale, setRenderScale] = useState<RenderScale>('1.0')
  const [targetKind, setTargetKind] = useState<'app' | 'display'>('app')
  const [app, setApp] = useState('Player')
  const [autoStart, setAutoStart] = useState(true)
  const [perAppProfiles, setPerAppProfiles] = useState(true)
  const [profileSaved, setProfileSaved] = useState(true)
  const [keepANEWarm, setKeepANEWarm] = useState(false)
  const [showHUD, setShowHUD] = useState(true)
  const [hudStyle, setHudStyle] = useState<HUDStyle>('detailed')
  const [hudCorner, setHudCorner] = useState<HUDCorner>('topRight')
  const [hdrMode, setHdrMode] = useState<HDRMode>('auto')
  const [running, setRunning] = useState(false)
  const [busy, setBusy] = useState(false)
  const [tab, setTab] = useState<Tab>('general')
  const [copied, setCopied] = useState(false)

  const src = CONTENT[content].src
  const out = running ? targetOutputFps(mode, src, hz) : src
  const gen = running ? generatedFps(mode, src, hz) : 0
  const steady = content !== 'games'
  const delay = running ? illustrativeDelayMs(mode, src, hz, steady) : 0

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
  const activeTab = TABS.find((t) => t.id === tab)!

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
          showHUD={showHUD}
          hudStyle={hudStyle}
          hudCorner={hudCorner}
          renderScale={Number(renderScale)}
          reduced={reduced}
          display={targetKind === 'display'}
          out={out}
          gen={gen}
          delay={delay}
        />

        {/* Settings window — mirrors Sources/Midframe/GUI/SettingsView.swift */}
        <div className="z-10 flex w-full overflow-hidden rounded-[16px] border border-white/[0.12] bg-[#1b1b1e] text-[13px] shadow-[0_30px_80px_-20px_rgba(0,0,0,0.85)] lg:absolute lg:bottom-[4%] lg:right-[3%] lg:h-[82%] lg:w-[min(660px,59%)]">
          {/* Sidebar */}
          <div className="hidden w-[184px] shrink-0 flex-col gap-5 border-r border-white/[0.08] bg-[#242427]/95 px-3 pb-3.5 pt-3 sm:flex">
            <div className="flex gap-2 px-1" aria-hidden>
              <span className="size-3 rounded-full bg-[#ff5f57]" />
              <span className="size-3 rounded-full bg-[#febc2e]" />
              <span className="size-3 rounded-full bg-[#28c840]" />
            </div>
            <div className="flex items-center gap-2.5 px-1">
              <span className="grid size-9 shrink-0 place-items-center rounded-[10px] border border-white/[0.08] bg-white/[0.07]">
                <LogoMark size={20} />
              </span>
              <div className="min-w-0">
                <p className="text-[13px] font-bold leading-tight">Midframe</p>
                <p className="mt-1 inline-flex items-center gap-1.5 rounded-full bg-white/[0.07] px-1.5 py-0.5 text-[10px] text-white/65" aria-live="polite">
                  <span className="size-1.5 rounded-full" style={{ background: statusColor }} aria-hidden />
                  {status}
                </p>
              </div>
            </div>
            <div role="tablist" aria-label="Settings sections" className="flex flex-col gap-1">
              {TABS.map((item) => {
                const selected = tab === item.id
                return (
                  <button
                    key={item.id}
                    id={`preview-tab-${item.id}`}
                    role="tab"
                    aria-selected={selected}
                    aria-controls="preview-tab-panel"
                    onClick={() => setTab(item.id)}
                    className={`flex items-center gap-2.5 rounded-[10px] px-2 py-1.5 text-left transition-colors ${selected ? 'bg-white/[0.11] font-semibold text-white' : 'text-white/80 hover:bg-white/[0.05]'}`}
                  >
                    <span
                      className="grid size-6 shrink-0 place-items-center rounded-[6px] text-white shadow-inner"
                      style={{ background: item.tint }}
                      aria-hidden
                    >
                      {item.icon}
                    </span>
                    <span className="truncate">{item.name}</span>
                  </button>
                )
              })}
            </div>
            <div className="mt-auto flex flex-col gap-2.5 border-t border-white/[0.08] pt-3">
              <div className="flex items-center gap-2 px-1">
                <span className="grid size-6 shrink-0 place-items-center text-white/55" aria-hidden>
                  {targetKind === 'app' ? <WindowIcon /> : <DisplayIcon />}
                </span>
                <div className="min-w-0">
                  <p className="flex items-center gap-1 text-[10px] text-white/55">
                    Capture target
                    {targetKind === 'app' && autoStart && (
                      <span title="Auto-start when app launches" aria-label="Auto-start on launch">
                        <BoltIcon />
                      </span>
                    )}
                  </p>
                  <p className="truncate text-[13px] font-medium text-white">
                    {targetKind === 'app' ? app : 'Built-in Display'}
                  </p>
                </div>
              </div>
              <StartButton running={running} busy={busy} onClick={toggle} />
            </div>
          </div>

          {/* Detail pane */}
          <div
            id="preview-tab-panel"
            role="tabpanel"
            aria-labelledby={`preview-tab-${tab}`}
            className="min-w-0 flex-1 overflow-y-auto bg-[#1b1b1e] p-3.5 sm:p-5"
          >
            <select
              className="mb-3 w-full rounded-md border border-white/10 bg-white/10 p-2 text-white sm:hidden"
              aria-label="Settings section"
              value={tab}
              onChange={(e) => setTab(e.target.value as Tab)}
            >
              {TABS.map((item) => (
                <option key={item.id} value={item.id} className="bg-[#1b1b1e]">
                  {item.name}
                </option>
              ))}
            </select>

            <div className="mb-4 flex items-start justify-between gap-3">
              <div>
                <h3 className="text-[20px] font-bold tracking-tight text-white">{activeTab.name}</h3>
                <p className="mt-0.5 text-[12px] text-white/55">{activeTab.subtitle}</p>
              </div>
              <div className="sm:hidden">
                <StartButton running={running} busy={busy} onClick={toggle} compact />
              </div>
            </div>

            {tab !== 'about' && running && !busy && (
              <div className="mb-4 rounded-[12px] border border-white/[0.08] bg-[#0a84ff]/[0.09] p-3" aria-label="Live telemetry (simulated)">
                <div className="flex flex-wrap items-end justify-between gap-3">
                  <p className="font-semibold text-white tnum">
                    <span className="text-[19px]">
                      {src} → {out}
                    </span>{' '}
                    <span className="text-[11px] font-normal text-white/55">fps</span>
                  </p>
                  <dl className="flex gap-4 text-[11px]">
                    <Metric k="Latency" v={mode === 'off' ? '—' : `≈${delay} ms`} />
                    <Metric k="Generated" v={`${gen} fps`} />
                    <Metric k="Source" v={`${src} fps`} />
                  </dl>
                </div>
                {steady && mode !== 'off' && (
                  <div className="mt-2.5 flex items-center gap-2 border-t border-white/[0.08] pt-2.5 text-[11px] text-white/80">
                    <span className="text-[#ff9f0a]" aria-hidden>≋</span>
                    Audio delay <span className="font-semibold text-white tnum">+{delay} ms</span>
                    <button
                      type="button"
                      className="ml-auto rounded-[6px] bg-white/[0.1] px-2 py-0.5 text-[11px] text-white hover:bg-white/[0.16]"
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
                <p className="mt-2 text-[10px] text-white/45">Simulated preview values.</p>
              </div>
            )}

            {tab === 'general' && (
              <div className="flex flex-col gap-3.5">
                <div>
                  <SectionTitle>Content Mode</SectionTitle>
                  <div className="grid grid-cols-3 gap-2" role="radiogroup" aria-label="Content mode">
                    {(Object.keys(CONTENT) as Content[]).map((c) => {
                      const selected = content === c
                      const tint = CONTENT[c].tint
                      return (
                        <button
                          key={c}
                          role="radio"
                          aria-checked={selected}
                          onClick={() => {
                            setContent(c)
                            restart()
                          }}
                          className="flex flex-col items-start gap-1 rounded-[12px] border px-2 py-2.5 text-left transition-colors sm:px-3"
                          style={{
                            borderColor: selected ? `${tint}70` : 'rgba(255,255,255,0.08)',
                            background: selected ? `${tint}22` : 'rgba(255,255,255,0.045)',
                          }}
                        >
                          <span className="flex w-full items-center justify-between" style={{ color: tint }}>
                            {CONTENT[c].icon}
                            {selected && <CheckCircleIcon />}
                          </span>
                          <span className="text-[12.5px] font-semibold leading-tight text-white">{CONTENT[c].title}</span>
                          <span className="text-[10.5px] text-white/55">{CONTENT[c].subtitle}</span>
                        </button>
                      )
                    })}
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
                      <div className="flex items-center gap-2">
                        <span className="text-white/55" aria-hidden title="Refresh targets">
                          <RefreshIcon />
                        </span>
                        <select
                          aria-label="App"
                          value={app}
                          disabled={running}
                          onChange={(e) => setApp(e.target.value)}
                          className="rounded-[7px] border border-white/[0.12] bg-white/[0.08] px-2.5 py-1 text-[12px] text-white disabled:opacity-50"
                        >
                          <option className="bg-[#1b1b1e]">Player</option>
                          <option className="bg-[#1b1b1e]">Arena</option>
                          <option className="bg-[#1b1b1e]">Browser</option>
                        </select>
                      </div>
                    ) : (
                      <span className="text-[12px] text-white/60 tnum">Built-in Display · {hz} Hz</span>
                    )}
                  </Row>
                  {targetKind === 'app' && (
                    <div className="px-3 py-2">
                      <Switch label="Auto-start when app launches" checked={autoStart} onChange={setAutoStart} />
                    </div>
                  )}
                  <div className="flex flex-wrap items-center justify-between gap-2 px-3 py-2">
                    <span className="text-[12px] text-white">Remember settings per app</span>
                    <div className="flex items-center gap-2">
                      {perAppProfiles && profileSaved && (
                        <>
                          <span className="rounded-full bg-white/[0.08] px-2 py-0.5 text-[10px] text-white/60">Saved</span>
                          <button
                            type="button"
                            onClick={() => setProfileSaved(false)}
                            className="rounded-[6px] bg-white/[0.1] px-2 py-0.5 text-[11px] font-medium text-white hover:bg-white/[0.16]"
                          >
                            Reset
                          </button>
                        </>
                      )}
                      <input
                        type="checkbox"
                        role="switch"
                        aria-label="Remember settings per app"
                        className="switch"
                        checked={perAppProfiles}
                        onChange={(e) => {
                          setPerAppProfiles(e.target.checked)
                          if (e.target.checked) setProfileSaved(true)
                        }}
                      />
                    </div>
                  </div>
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
                  <div className="px-3 py-2.5">
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <label htmlFor="preview-render-scale" className="text-[12px] text-white">
                        Resolution Scale
                      </label>
                      <select
                        id="preview-render-scale"
                        value={renderScale}
                        onChange={(e) => setRenderScale(e.target.value as RenderScale)}
                        className="rounded-[7px] border border-white/[0.12] bg-white/[0.08] px-2 py-1 text-[11.5px] text-white"
                      >
                        {RENDER_SCALES.map((s) => (
                          <option key={s.value} value={s.value} className="bg-[#1b1b1e]">
                            {s.label}
                          </option>
                        ))}
                      </select>
                    </div>
                    <p className="mt-1 text-[10.5px] text-white/50">
                      {content === 'games'
                        ? 'On Retina, 75% renders 44% fewer pixels. Try 67% for demanding games.'
                        : 'Lower scales reduce GPU load with a softer image.'}
                    </p>
                  </div>
                  <div className="px-3 py-2.5">
                    <Switch
                      label="Keep Neural Engine warm (Games, plugged in)"
                      hint="Reduces inference latency in 30 fps games. Pauses on battery or under thermal pressure."
                      checked={keepANEWarm}
                      onChange={setKeepANEWarm}
                    />
                  </div>
                </Group>
              </div>
            )}

            {tab === 'display' && (
              <div className="flex flex-col gap-3.5">
                <div className="mx-auto w-full max-w-[340px]">
                  <div className="relative aspect-[16/9] overflow-hidden rounded-[12px] border border-white/[0.12] bg-gradient-to-br from-[#5d4099] via-[#b8677f] to-[#f1b66d] p-2">
                    <div className="absolute inset-x-0 top-0 h-3.5 bg-black/30" />
                    {(
                      [
                        ['topLeft', 'left-2 top-5', 'Top Left'],
                        ['topRight', 'right-2 top-5', 'Top Right'],
                        ['bottomLeft', 'bottom-2 left-2', 'Bottom Left'],
                        ['bottomRight', 'bottom-2 right-2', 'Bottom Right'],
                      ] as const
                    ).map(([corner, pos, label]) => {
                      const active = hudCorner === corner
                      return (
                        <button
                          key={corner}
                          type="button"
                          onClick={() => setHudCorner(corner)}
                          aria-label={`Place HUD at ${label}`}
                          aria-pressed={active}
                          className={`absolute rounded-[5px] px-1.5 py-1 font-mono text-[9px] transition-all ${pos} ${
                            active
                              ? 'bg-black/75 text-white ring-1 ring-white/40'
                              : 'border border-dashed border-white/50 bg-black/20 text-white/75 hover:bg-black/40'
                          }`}
                        >
                          {active ? (hudStyle === 'detailed' ? `${src}→${out} fps` : `${out} fps`) : label}
                        </button>
                      )
                    })}
                  </div>
                  <p className="mt-1.5 text-[10.5px] text-white/50">Click a corner to move the HUD.</p>
                </div>

                <Group title="On-screen HUD">
                  <div className="px-3 py-2">
                    <Switch label="Show on-screen HUD" checked={showHUD} onChange={setShowHUD} />
                  </div>
                  <Row label="HUD style">
                    <MacSeg
                      ariaLabel="HUD style"
                      value={hudStyle}
                      onChange={setHudStyle}
                      options={[
                        ['compact', 'Compact'],
                        ['detailed', 'Detailed'],
                      ]}
                    />
                  </Row>
                </Group>

                <Group title="Display">
                  <div className="px-3 py-2.5">
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <span className="text-[12px] text-white">HDR / EDR</span>
                      <MacSeg
                        ariaLabel="HDR / EDR"
                        value={hdrMode}
                        onChange={setHdrMode}
                        options={[
                          ['auto', 'Auto'],
                          ['on', 'On'],
                          ['off', 'Off'],
                        ]}
                      />
                    </div>
                    <p className="mt-1.5 text-[10.5px] text-white/50">
                      Preserves 10-bit HDR highlights on XDR displays. Auto enables HDR only on HDR-capable screens.
                    </p>
                  </div>
                </Group>
              </div>
            )}

            {tab === 'shortcuts' && (
              <div className="flex flex-col gap-3">
                <Group title="Global Shortcuts">
                  <Row label="Start / Stop Frame Generation">
                    <span className="flex gap-1">
                      {site.shortcut.map((k) => (
                        <kbd
                          key={k}
                          className="grid h-6 min-w-6 place-items-center rounded-[5px] border border-white/12 bg-white/[0.08] px-1 text-[12px] text-white"
                        >
                          {k}
                        </kbd>
                      ))}
                    </span>
                  </Row>
                  <Row label="Toggle On-Screen HUD">
                    <span className="rounded-[5px] border border-white/10 bg-white/[0.05] px-2 py-0.5 text-[11px] text-white/55">
                      Not set
                    </span>
                  </Row>
                </Group>
                <p className="px-1 text-[10.5px] text-white/50">
                  Global shortcuts work inside fullscreen games without Accessibility permission.
                </p>
              </div>
            )}

            {tab === 'about' && (
              <div className="flex flex-col gap-4">
                <div className="flex items-center gap-3.5">
                  <img src="/icon.svg" alt="" width={60} height={60} className="size-15 shrink-0" />
                  <div>
                    <p className="text-[19px] font-bold leading-tight text-white">Midframe</p>
                    <p className="mt-0.5 text-[12px] text-white/65">
                      {site.version ? `Version ${site.version} (Alpha)` : 'Development build'}
                    </p>
                    <a
                      href={`${site.repoUrl}/releases`}
                      rel="noopener"
                      className="mt-0.5 inline-block text-[12px] text-[#64a8ff] hover:underline"
                    >
                      Releases on GitHub
                    </a>
                  </div>
                </div>
                <Group title="Software Updates">
                  <div className="px-3 py-2.5 text-[12px] text-white/70">
                    Checks GitHub Releases automatically for signed updates. No telemetry is collected.
                  </div>
                </Group>
              </div>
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
      className={`flex items-center gap-1.5 rounded-[10px] px-3 py-2 text-[13px] font-semibold text-white transition-colors disabled:opacity-70 ${
        running ? 'bg-[#ff453a] hover:bg-[#ff5a50]' : 'bg-[#0a84ff] hover:bg-[#2b95ff]'
      } ${compact ? '' : 'w-full'}`}
    >
      <span aria-hidden className="text-[9px]">{running ? '■' : '▶'}</span>
      {running ? 'Stop' : 'Start'}
      {!compact && <span className="ml-auto rounded-[4px] bg-white/20 px-1.5 py-px font-mono text-[10px] font-medium">⌃⌥F</span>}
    </button>
  )
}

function Metric({ k, v }: { k: string; v: string }) {
  return (
    <div>
      <dt className="text-[10px] text-white/55">{k}</dt>
      <dd className="font-semibold text-white tnum">{v}</dd>
    </div>
  )
}

function SectionTitle({ children }: { children: React.ReactNode }) {
  return <p className="mb-1.5 px-1 text-[11.5px] font-semibold text-white/90">{children}</p>
}

function Group({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <div>
      <SectionTitle>{title}</SectionTitle>
      <div className="divide-y divide-white/[0.08] rounded-[12px] border border-white/[0.08] bg-white/[0.045]">{children}</div>
    </div>
  )
}

function Row({ label, children }: { label: string; children: React.ReactNode }) {
  return (
    <div className="flex flex-wrap items-center justify-between gap-2 px-3 py-2">
      <span className="text-[12px] text-white">{label}</span>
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
    <div role="radiogroup" aria-label={ariaLabel} className={`inline-flex rounded-[8px] bg-white/[0.09] p-0.5 ${disabled ? 'opacity-50' : ''}`}>
      {options.map(([v, l]) => (
        <button
          key={v}
          type="button"
          role="radio"
          aria-checked={value === v}
          disabled={disabled}
          onClick={() => onChange(v)}
          className={`rounded-[6px] px-2.5 py-0.5 text-[11.5px] transition-colors ${
            value === v ? 'bg-[#5c5c60] font-medium text-white shadow-sm' : 'text-white/75 hover:text-white'
          }`}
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
  showHUD: boolean
  hudStyle: HUDStyle
  hudCorner: HUDCorner
  renderScale: number
  reduced: boolean
  display: boolean
  out: number
  gen: number
  delay: number
}) {
  const { content, app, running, showHUD, hudStyle, hudCorner, display, src, out, gen, delay, mode } = props
  const propsRef = useRef(props)
  propsRef.current = props
  const { ref, active } = useActive<HTMLDivElement>()
  const canvasRef = useRef<HTMLCanvasElement | null>(null)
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
      const scale = p.renderScale
      if (c.dataset.size !== `${w}x${h}x${scale}`) {
        c.dataset.size = `${w}x${h}x${scale}`
        scene.resize(w, h, (window.devicePixelRatio || 1) * scale)
      }
      const target = targetOutputFps(p.mode, p.src, p.hz)
      const tSrc = quantize(t.current, p.src)
      const tShow = p.running && p.mode !== 'off' ? (target >= p.hz - 0.5 ? t.current : quantize(t.current, target)) : tSrc
      const v = { tCam: tShow, tContent: tSrc, tRaw: t.current, generated: tShow !== tSrc }
      scene.render({ left: v, right: v, splitPx: w, w, h, dpr: window.devicePixelRatio || 1, srcFps: p.src })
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

  const hudPos =
    hudCorner === 'topLeft'
      ? 'left-2 top-2'
      : hudCorner === 'topRight'
        ? 'right-2 top-2'
        : hudCorner === 'bottomLeft'
          ? 'bottom-2 left-2'
          : 'bottom-2 right-2'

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
        {usedFallback && (
          <p className="pointer-events-none absolute left-2 top-2 max-w-[calc(100%-8.5rem)] rounded-[6px] bg-black/70 px-2 py-1 text-[10px] leading-tight text-white">
            Showing a movie scene because WebGL is unavailable.
          </p>
        )}
        {showHUD && (
          <div className={`pointer-events-none absolute rounded-[6px] bg-black/70 px-2 py-1.5 font-mono text-[10px] leading-[1.5] text-white tnum ${hudPos}`}>
            {running ? (
              hudStyle === 'detailed' ? (
                <>
                  <div>src {src} · out {out}</div>
                  <div>gen {gen} · hold 0</div>
                  <div>glass {mode === 'off' ? '—' : `≈${delay} ms`}</div>
                </>
              ) : (
                <div>{out} fps</div>
              )
            ) : (
              <div className="text-white/60">Midframe idle · {src} fps</div>
            )}
          </div>
        )}
      </div>
    </div>
  )
}

function GameIcon() {
  return (
    <svg width="15" height="15" viewBox="0 0 16 16" fill="currentColor" aria-hidden>
      <path d="M4.5 4h7A3.5 3.5 0 0 1 15 7.5v1.8a2.2 2.2 0 0 1-3.9 1.4L10 9.5H6l-1.1 1.2A2.2 2.2 0 0 1 1 9.3V7.5A3.5 3.5 0 0 1 4.5 4Zm-.2 2v1.1H3.2v.9h1.1v1.1h.9V8h1.1v-.9H5.2V6h-.9Zm6.8.4a.6.6 0 1 0 0 1.2.6.6 0 0 0 0-1.2Zm1.4 1.3a.6.6 0 1 0 0 1.2.6.6 0 0 0 0-1.2Z" />
    </svg>
  )
}
function SparkIcon() {
  return (
    <svg width="15" height="15" viewBox="0 0 16 16" fill="currentColor" aria-hidden>
      <rect x="1" y="3.5" width="14" height="9.5" rx="1.6" fill="none" stroke="currentColor" strokeWidth="1.4" />
      <path d="M8 5.2 8.8 7.4 11 8.2 8.8 9 8 11.2 7.2 9 5 8.2 7.2 7.4Z" />
    </svg>
  )
}
function FilmIcon() {
  return (
    <svg width="15" height="15" viewBox="0 0 16 16" fill="currentColor" aria-hidden>
      <path d="M2 2.5h12v11H2zM3.2 3.7v1.4h1.4V3.7zm0 3.6v1.4h1.4V7.3zm0 3.6v1.4h1.4v-1.4zm8.2-7.2v1.4h1.4V3.7zm0 3.6v1.4h1.4V7.3zm0 3.6v1.4h1.4v-1.4zM5.8 3.7v8.6h4.4V3.7z" fillRule="evenodd" />
    </svg>
  )
}
function CheckCircleIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="currentColor" aria-hidden>
      <path d="M8 1.5a6.5 6.5 0 1 0 0 13 6.5 6.5 0 0 0 0-13Zm3.1 4.9-3.6 3.7a.75.75 0 0 1-1.06 0L4.9 8.56a.75.75 0 1 1 1.06-1.06l1 1 3.08-3.16a.75.75 0 1 1 1.06 1.06Z" />
    </svg>
  )
}
function SlidersIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" aria-hidden>
      <path d="M2.5 4h11M2.5 8h11M2.5 12h11" />
      <circle cx="5.5" cy="4" r="1.4" fill="currentColor" />
      <circle cx="10.5" cy="8" r="1.4" fill="currentColor" />
      <circle cx="6.5" cy="12" r="1.4" fill="currentColor" />
    </svg>
  )
}
function DisplayIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
      <rect x="1.8" y="2.8" width="12.4" height="8.4" rx="1.4" />
      <path d="M5.5 13.4h5M8 11.2v2.2" />
    </svg>
  )
}
function KeyboardIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
      <rect x="1.5" y="3.8" width="13" height="8.4" rx="1.4" />
      <path d="M4 6.8h.8M6.6 6.8h.8M9.2 6.8h.8M11.8 6.8h.4M4 9.5h8" />
    </svg>
  )
}
function InfoIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" aria-hidden>
      <circle cx="8" cy="8" r="5.8" />
      <path d="M8 7.5v3.3" />
      <circle cx="8" cy="5.2" r="0.6" fill="currentColor" stroke="none" />
    </svg>
  )
}
function WindowIcon() {
  return (
    <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" aria-hidden>
      <rect x="1.8" y="3" width="12.4" height="10" rx="1.8" />
      <path d="M1.8 6h12.4" />
    </svg>
  )
}
function RefreshIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
      <path d="M13 8a5 5 0 1 1-1.3-3.35M13 3.2v2.4h-2.4" />
    </svg>
  )
}
function BoltIcon() {
  return (
    <svg width="9" height="9" viewBox="0 0 12 12" fill="currentColor" aria-hidden>
      <path d="M7.2 1 2.2 6.8H6L4.8 11l5-5.8H6L7.2 1Z" />
    </svg>
  )
}
