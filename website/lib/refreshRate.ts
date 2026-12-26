'use client'
import { useSyncExternalStore } from 'react'
import { snapHz } from './framegen'

/**
 * Measures the browser's actual animation-frame rate. Browsers may throttle
 * requestAnimationFrame (Safari caps it at 60 Hz by default even on 120 Hz
 * ProMotion panels), so this is what the page can really show — not
 * necessarily what the panel supports.
 */
let hz = 60
let measured = false
let measuring = false
const listeners = new Set<() => void>()

function measure() {
  if (measuring || typeof window === 'undefined') return
  measuring = true
  const samples: number[] = []
  let last = -1
  const step = (now: number) => {
    if (last >= 0) samples.push(now - last)
    last = now
    if (samples.length < 90) {
      requestAnimationFrame(step)
      return
    }
    samples.sort((a, b) => a - b)
    const median = samples[Math.floor(samples.length / 2)]
    if (median > 0) {
      hz = snapHz(1000 / median)
      measured = true
    }
    measuring = false
    listeners.forEach((l) => l())
  }
  requestAnimationFrame(step)
}

function subscribe(cb: () => void) {
  listeners.add(cb)
  if (!measured) measure()
  const onVis = () => {
    if (document.visibilityState === 'visible') setTimeout(measure, 300)
  }
  document.addEventListener('visibilitychange', onVis)
  return () => {
    listeners.delete(cb)
    document.removeEventListener('visibilitychange', onVis)
  }
}

export function getDisplayHz() {
  return hz
}

export function useDisplayHz(): { hz: number; measured: boolean } {
  const value = useSyncExternalStore(
    subscribe,
    () => (measured ? hz : -hz),
    () => -60,
  )
  return { hz: Math.abs(value), measured: value > 0 }
}
