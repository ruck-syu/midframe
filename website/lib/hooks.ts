'use client'
import { useEffect, useRef, useState, useSyncExternalStore } from 'react'

function subscribeReducedMotion(cb: () => void) {
  const mq = window.matchMedia('(prefers-reduced-motion: reduce)')
  mq.addEventListener('change', cb)
  return () => mq.removeEventListener('change', cb)
}

export function useReducedMotion(): boolean {
  return useSyncExternalStore(
    subscribeReducedMotion,
    () => window.matchMedia('(prefers-reduced-motion: reduce)').matches,
    () => false,
  )
}

/** True while the element is near the viewport and the page is visible. */
export function useActive<T extends Element>(rootMargin = '120px') {
  const ref = useRef<T | null>(null)
  const [inView, setInView] = useState(false)
  const [pageVisible, setPageVisible] = useState(true)

  useEffect(() => {
    const el = ref.current
    if (!el) return
    const io = new IntersectionObserver(([entry]) => setInView(entry.isIntersecting), { rootMargin })
    io.observe(el)
    return () => io.disconnect()
  }, [rootMargin])

  useEffect(() => {
    const onVis = () => setPageVisible(document.visibilityState === 'visible')
    onVis()
    document.addEventListener('visibilitychange', onVis)
    return () => document.removeEventListener('visibilitychange', onVis)
  }, [])

  return { ref, active: inView && pageVisible, inView }
}

/** Mounts children once the element has come near the viewport. */
export function useLazyMount<T extends Element>(rootMargin = '600px') {
  const ref = useRef<T | null>(null)
  const [mounted, setMounted] = useState(false)
  useEffect(() => {
    const el = ref.current
    if (!el || mounted) return
    const io = new IntersectionObserver(
      ([entry]) => {
        if (entry.isIntersecting) {
          setMounted(true)
          io.disconnect()
        }
      },
      { rootMargin },
    )
    io.observe(el)
    return () => io.disconnect()
  }, [mounted, rootMargin])
  return { ref, mounted }
}

/** Runs cb on every animation frame while `active`. cb receives (now, dt). */
export function useRaf(active: boolean, cb: (now: number, dt: number) => void) {
  const cbRef = useRef(cb)
  cbRef.current = cb
  useEffect(() => {
    if (!active) return
    let id = 0
    let last = -1
    const loop = (now: number) => {
      const dt = last < 0 ? 0 : Math.min(0.1, (now - last) / 1000)
      last = now
      cbRef.current(now, dt)
      id = requestAnimationFrame(loop)
    }
    id = requestAnimationFrame(loop)
    return () => cancelAnimationFrame(id)
  }, [active])
}

/** Sizes a canvas to its CSS box at a capped device pixel ratio. */
export function fitCanvas(canvas: HTMLCanvasElement, maxDpr = 2) {
  const dpr = Math.min(window.devicePixelRatio || 1, maxDpr)
  const w = Math.max(1, Math.round(canvas.clientWidth * dpr))
  const h = Math.max(1, Math.round(canvas.clientHeight * dpr))
  if (canvas.width !== w || canvas.height !== h) {
    canvas.width = w
    canvas.height = h
  }
  return { w, h, dpr }
}
