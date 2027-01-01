'use client'
import { useState } from 'react'
import { FrameGenDemo } from '@/components/FrameGenDemo'
import { animeScene, filmSceneFull, gameScene, heroScene, roadScene } from '@/lib/scenes'
import type { DemoScene } from '@/scenes/types'

const scenes = [
  {
    title: 'Road trip',
    scene: roadScene,
    fps: 30,
    icon: 'M3 12l2-6h14l2 6M2 12h20v6H2zM5 18v2m14-2v2M5 15h2m10 0h2',
    hint: 'Follow the railings as they zip past. The extra frames make each jump a little smaller.',
  },
  {
    title: 'Games',
    scene: gameScene,
    fps: 30,
    icon: 'M8 6h8q4 0 5 6l1 5q0 4-4 1l-3-3H9l-3 3q-4 3-4-1l1-5q1-6 5-6ZM6 11h4M8 9v4m7-2h.2m2.5-2h.2',
    hint: 'Drag to look around or move with the arrow keys. Games mode smooths camera turns at full resolution. It adds some delay, so it’s best for casual play.',
  },
  {
    title: 'Anime',
    scene: animeScene,
    fps: 24,
    icon: 'M10 3Q11 11 19 12Q11 13 10 21Q9 13 1 12Q9 11 10 3ZM19 2v5m-2.5-2.5h5M19 17v4m-2-2h4',
    hint: 'Watch the hills behind the runner. Anime mode smooths the camera pan while keeping each drawing intact.',
  },
  {
    title: 'Movies',
    scene: filmSceneFull,
    fps: 24,
    icon: 'M3 10h18v10H3zM3 10 2 6l18-4 1 4zM7 5l3 3m3-4 3 3',
    hint: 'Look past the subtitles at the passing streetlights. Movies & Shows mode smooths movement, even with film grain.',
  },
  {
    title: 'Flythrough',
    scene: heroScene,
    fps: 30,
    icon: 'M2 11 22 3l-8 19-3-8-9-3ZM11 14 22 3',
    hint: 'Watch the pillars at the edges of the screen. Slow down playback in the demo settings to see the extra frames.',
  },
]

function BlendToggle({ scene }: { scene: DemoScene | null }) {
  const [on, setOn] = useState(false)
  return (
    <button
      type="button"
      aria-pressed={on}
      disabled={!scene}
      onClick={() => {
        scene?.setOption?.('blend', !on)
        setOn(!on)
      }}
      className="option"
    >
      {on ? 'Restore original drawings' : 'Compare with blurry blending'}
    </button>
  )
}

export function ContentModes() {
  const [choice, setChoice] = useState(scenes[0])
  const { title, scene, fps, hint } = choice
  return (
    <div id="experience">
      <FrameGenDemo
        key={title}
        ariaLabel={`${title} frame comparison`}
        scene={scene}
        fallback={scene === gameScene || scene === heroScene ? filmSceneFull : undefined}
        pointerMode={scene === gameScene ? 'scene' : 'split'}
        defaultSplit={scene === animeScene ? 35 : scene === gameScene ? 40 : 50}
        defaultSourceFps={fps}
        defaultMode={fps === 30 ? '3x' : 'auto'}
        sourceOptions={fps === 24 ? [24, 30] : undefined}
        aspect="2.55 / 1"
        viewportClassName={scene === gameScene ? 'cursor-grab active:cursor-grabbing' : 'cursor-ew-resize'}
        overlay={
          scene === gameScene ? (
            <span aria-hidden className="crosshair">
              +
            </span>
          ) : scene === filmSceneFull ? (
            <p aria-hidden className="subtitle">
              We were always going to miss the last ferry.
            </p>
          ) : null
        }
        showMotionToggle
        extraControls={scene === animeScene ? (s) => <BlendToggle scene={s} /> : undefined}
      />
      <div className="scene-list" role="group" aria-label="Choose a scene">
        {scenes.map((item) => (
          <button key={item.title} type="button" aria-pressed={choice === item} onClick={() => setChoice(item)}>
            <svg
              aria-hidden
              width="21"
              height="21"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="1.9"
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <path d={item.icon} />
            </svg>
            {item.title}
          </button>
        ))}
      </div>
      <p aria-live="polite" className="scene-note">
        {hint}
      </p>
    </div>
  )
}
