'use client'
import dynamic from 'next/dynamic'
import { useState } from 'react'

const chapters = [
  { title: 'Where do the extra frames go?', View: dynamic(() => import('./FrameAnatomy').then((m) => m.FrameAnatomy)) },
  { title: 'What difference does my display make?', View: dynamic(() => import('./RefreshRate').then((m) => m.RefreshRate)) },
  { title: 'How does Midframe track motion?', View: dynamic(() => import('./Pipeline').then((m) => m.Pipeline)) },
  { title: 'Which engine should I use?', View: dynamic(() => import('./Engines').then((m) => m.Engines)) },
  { title: 'How fast is it on an M1 Pro?', View: dynamic(() => import('./Performance').then((m) => m.Performance)) },
]

export function UnderTheHood() {
  const [open, setOpen] = useState(false)
  const [active, setActive] = useState(0)
  const View = chapters[active].View
  return (
    <section aria-label="Technical details" className="mt-10">
      <div className="shell">
        <button type="button" className="chapter" aria-expanded={open} aria-controls="hood-content" onClick={() => setOpen(!open)}>
          Explore the technical details
        </button>
      </div>
      <div id="hood-content" hidden={!open}>
        <div className="shell flex flex-wrap gap-2 py-6" role="group" aria-label="Technical topics">
          {chapters.map(({ title }, i) => (
            <button
              type="button"
              key={title}
              aria-pressed={active === i}
              className="option border border-line"
              onClick={() => setActive(i)}
            >
              {title}
            </button>
          ))}
        </div>
        <div className="technical">{open && <View />}</div>
      </div>
    </section>
  )
}
