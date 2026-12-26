import type { Arrow, DemoScene, RenderArgs, ViewTime } from './types'

/**
 * Helper for Canvas 2D scenes. `draw` paints the whole frame for one view;
 * the helper clips it to the left/right halves of the comparison.
 */
export function create2DScene(opts: {
  draw: (ctx: CanvasRenderingContext2D, w: number, h: number, v: ViewTime, srcFps: number, options: Record<string, unknown>) => void
  vectors?: (tA: number, tB: number, w: number, h: number) => Arrow[]
  options?: Record<string, unknown>
  maxDpr?: number
}): DemoScene {
  let ctx: CanvasRenderingContext2D | null = null
  let canvas: HTMLCanvasElement | null = null
  const options = { ...(opts.options ?? {}) }
  let W = 1
  let H = 1
  let DPR = 1
  return {
    mount(c) {
      canvas = c
      ctx = c.getContext('2d', { alpha: false })
      return !!ctx
    },
    resize(w, h, dpr) {
      W = w
      H = h
      DPR = Math.min(dpr, opts.maxDpr ?? 2)
      if (canvas) {
        canvas.width = Math.max(1, Math.round(w * DPR))
        canvas.height = Math.max(1, Math.round(h * DPR))
      }
    },
    render(a: RenderArgs) {
      if (!ctx) return
      const sameFrame = a.left.tCam === a.right.tCam && a.left.tContent === a.right.tContent && !options.blend
      ctx.setTransform(DPR, 0, 0, DPR, 0, 0)
      if (sameFrame) {
        opts.draw(ctx, W, H, a.left, a.srcFps, options)
        return
      }
      const split = Math.max(0, Math.min(W, a.splitPx))
      if (split > 0) {
        ctx.save()
        ctx.beginPath()
        ctx.rect(0, 0, split, H)
        ctx.clip()
        opts.draw(ctx, W, H, a.left, a.srcFps, { ...options, blend: false })
        ctx.restore()
      }
      if (split < W) {
        ctx.save()
        ctx.beginPath()
        ctx.rect(split, 0, W - split, H)
        ctx.clip()
        opts.draw(ctx, W, H, a.right, a.srcFps, options)
        ctx.restore()
      }
    },
    vectors: opts.vectors,
    setOption(k, v) {
      options[k] = v
    },
    dispose() {
      ctx = null
      canvas = null
    },
  }
}

/** Deterministic pseudo-random in [0,1) from an integer seed. */
export function hash(n: number): number {
  let x = Math.imul(n ^ 0x9e3779b9, 0x85ebca6b)
  x ^= x >>> 13
  x = Math.imul(x, 0xc2b2ae35)
  x ^= x >>> 16
  return (x >>> 0) / 4294967296
}

/** Positive modulo. */
export function mod(a: number, n: number): number {
  return ((a % n) + n) % n
}
