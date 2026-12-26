import { create2DScene, hash, mod } from './draw2d'
import type { Arrow, DemoScene, ViewTime } from './types'

/**
 * "Coast road at dusk" — an original procedural shot in 2.39:1. A slow
 * camera pan, a car crossing the frame, lamp posts and grass at different
 * depths, and film grain that changes with each real source frame.
 */

const PAN = 7 // units of H/100 per second (slow, cinematic)
const L = { far: 0.15, cliffs: 0.35, lamps: 0.85, grass: 1.6 }

let grainTiles: HTMLCanvasElement[] | null = null
function grain(): HTMLCanvasElement[] {
  if (grainTiles) return grainTiles
  grainTiles = []
  for (let k = 0; k < 6; k++) {
    const c = document.createElement('canvas')
    c.width = c.height = 160
    const g = c.getContext('2d')
    if (!g) continue
    const img = g.createImageData(160, 160)
    for (let i = 0; i < 160 * 160; i++) {
      const v = Math.floor(hash(i * 7 + k * 100003) * 255)
      img.data[i * 4] = img.data[i * 4 + 1] = img.data[i * 4 + 2] = v
      img.data[i * 4 + 3] = 255
    }
    g.putImageData(img, 0, 0)
    grainTiles.push(c)
  }
  return grainTiles
}

/** Letterbox rect for 2.39:1 inside w×h. */
export function filmRect(w: number, h: number) {
  const ar = 2.39
  let fw = w
  let fh = w / ar
  if (fh > h) {
    fh = h
    fw = h * ar
  }
  return { x: (w - fw) / 2, y: (h - fh) / 2, w: fw, h: fh }
}

export function createFilmScene(opts: { letterbox?: boolean; grain?: boolean } = {}): DemoScene {
  const letterbox = opts.letterbox ?? true
  const useGrain = opts.grain ?? true
  return create2DScene({
    draw(ctx, w, h, v: ViewTime, srcFps) {
      ctx.fillStyle = '#000'
      ctx.fillRect(0, 0, w, h)
      const r = letterbox ? filmRect(w, h) : { x: 0, y: 0, w, h }
      ctx.save()
      ctx.beginPath()
      ctx.rect(r.x, r.y, r.w, r.h)
      ctx.clip()
      ctx.translate(r.x, r.y)
      drawShot(ctx, r.w, r.h, v.tCam)
      if (useGrain) {
        const tiles = grain()
        const fi = Math.floor(v.tContent * srcFps + 1e-7)
        const tile = tiles[mod(fi, tiles.length)]
        ctx.globalCompositeOperation = 'overlay'
        ctx.globalAlpha = 0.16
        const ox = Math.floor(hash(fi * 3) * 160)
        const oy = Math.floor(hash(fi * 5) * 160)
        for (let y = -oy; y < r.h; y += 160) for (let x = -ox; x < r.w; x += 160) ctx.drawImage(tile, x, y)
        ctx.globalCompositeOperation = 'source-over'
        ctx.globalAlpha = 1
      }
      // Vignette.
      const vg = ctx.createRadialGradient(r.w / 2, r.h / 2, r.h * 0.4, r.w / 2, r.h / 2, r.w * 0.62)
      vg.addColorStop(0, 'rgba(0,0,0,0)')
      vg.addColorStop(1, 'rgba(0,0,0,0.55)')
      ctx.fillStyle = vg
      ctx.fillRect(0, 0, r.w, r.h)
      ctx.restore()
    },
    vectors(tA, tB, w, h) {
      const r = letterbox ? filmRect(w, h) : { x: 0, y: 0, w, h }
      const u = r.h / 100
      const d = (tB - tA) * PAN * u
      const out: Arrow[] = []
      const step = Math.max(26, r.w / 28)
      const carA = carX(tA, r.w, u)
      const carB = carX(tB, r.w, u)
      for (let y = r.y + step / 2; y < r.y + r.h; y += step) {
        for (let x = r.x + step / 2; x < r.x + r.w; x += step) {
          const yf = (y - r.y) / r.h
          // Subtitles region is static text.
          if (yf > 0.8 && Math.abs(x - (r.x + r.w / 2)) < r.w * 0.28) {
            out.push({ x, y, dx: 0, dy: 0 })
            continue
          }
          const lx = x - r.x
          if (yf > 0.6 && yf < 0.74 && lx > carA - 2 * u && lx < carA + 26 * u) {
            out.push({ x, y, dx: carB - carA, dy: 0 })
            continue
          }
          const layer = yf < 0.42 ? L.far : yf < 0.58 ? L.cliffs : yf < 0.86 ? L.lamps : L.grass
          out.push({ x, y, dx: -d * layer, dy: 0 })
        }
      }
      return out
    },
  })
}

function carX(t: number, w: number, u: number) {
  return mod(t * 30 * u - t * PAN * u * L.lamps, w + 80 * u) - 40 * u
}

function drawShot(ctx: CanvasRenderingContext2D, w: number, h: number, t: number) {
  const u = h / 100
  const cam = t * PAN * u

  // Sky.
  const sky = ctx.createLinearGradient(0, 0, 0, h * 0.55)
  sky.addColorStop(0, '#1d2333')
  sky.addColorStop(0.6, '#5a4a55')
  sky.addColorStop(1, '#c98a62')
  ctx.fillStyle = sky
  ctx.fillRect(0, 0, w, h)

  // Low sun.
  const sx = w * 0.62 - cam * L.far
  const sun = ctx.createRadialGradient(sx, h * 0.5, 0, sx, h * 0.5, 28 * u)
  sun.addColorStop(0, 'rgba(255,214,160,0.95)')
  sun.addColorStop(0.18, 'rgba(255,190,130,0.55)')
  sun.addColorStop(1, 'rgba(255,170,120,0)')
  ctx.fillStyle = sun
  ctx.fillRect(0, 0, w, h)

  // Sea.
  ctx.fillStyle = '#2c3442'
  ctx.fillRect(0, h * 0.52, w, h * 0.2)
  ctx.fillStyle = 'rgba(255,205,150,0.35)'
  for (let i = 0; i < 26; i++) {
    const y = h * 0.53 + hash(i * 7) * h * 0.17
    const len = (6 + hash(i * 9) * 26) * u
    const x = mod(hash(i * 13) * w * 1.5 - cam * L.far * 1.3 - t * 2 * u, w + len) - len
    ctx.fillRect(x, y, len, Math.max(1, 0.3 * u))
  }

  // Cliffs.
  ctx.fillStyle = '#1a1c24'
  ctx.beginPath()
  ctx.moveTo(0, h)
  const off = cam * L.cliffs
  for (let x = -4; x <= w + 6; x += 6) {
    const X = x + off
    const y = h * 0.56 - (Math.max(0, Math.sin(X / (60 * u))) * 14 + Math.sin(X / (13 * u)) * 1.5 + 2) * u
    ctx.lineTo(x, y)
  }
  ctx.lineTo(w, h)
  ctx.closePath()
  ctx.fill()

  // Road.
  ctx.fillStyle = '#101218'
  ctx.fillRect(0, h * 0.7, w, h * 0.3)
  ctx.fillStyle = 'rgba(230,220,200,0.25)'
  const dash = 14 * u
  const doff = mod(cam * L.lamps, dash * 2)
  for (let x = -doff; x < w; x += dash * 2) ctx.fillRect(x, h * 0.755, dash, Math.max(1, 0.5 * u))

  // Car — moves independently of the pan.
  const cx = carX(t, w, u)
  const cy = h * 0.66
  ctx.fillStyle = '#0b0c10'
  ctx.beginPath()
  ctx.moveTo(cx, cy + 6 * u)
  ctx.lineTo(cx + 2 * u, cy + 1.5 * u)
  ctx.lineTo(cx + 7 * u, cy)
  ctx.lineTo(cx + 15 * u, cy)
  ctx.lineTo(cx + 20 * u, cy + 2 * u)
  ctx.lineTo(cx + 24 * u, cy + 2.6 * u)
  ctx.lineTo(cx + 24 * u, cy + 6 * u)
  ctx.closePath()
  ctx.fill()
  ctx.fillStyle = 'rgba(255,170,110,0.55)'
  ctx.fillRect(cx + 8 * u, cy + 0.8 * u, 6 * u, 1.6 * u)
  const beam = ctx.createLinearGradient(cx + 24 * u, 0, cx + 60 * u, 0)
  beam.addColorStop(0, 'rgba(255,240,210,0.5)')
  beam.addColorStop(1, 'rgba(255,240,210,0)')
  ctx.fillStyle = beam
  ctx.beginPath()
  ctx.moveTo(cx + 24 * u, cy + 3.4 * u)
  ctx.lineTo(cx + 60 * u, cy + 1 * u)
  ctx.lineTo(cx + 60 * u, cy + 8 * u)
  ctx.closePath()
  ctx.fill()
  ctx.fillStyle = '#fff4dc'
  ctx.fillRect(cx + 23 * u, cy + 3 * u, 1.2 * u, 1 * u)

  // Lamp posts.
  const ls = 46 * u
  const loff = cam * L.lamps
  const first = Math.floor(loff / ls) - 1
  for (let i = first; i < first + Math.ceil(w / ls) + 3; i++) {
    const x = i * ls - loff
    ctx.fillStyle = '#07080b'
    ctx.fillRect(x, h * 0.28, 0.9 * u, h * 0.44)
    ctx.fillRect(x, h * 0.28, 5 * u, 0.8 * u)
    const glow = ctx.createRadialGradient(x + 5 * u, h * 0.295, 0, x + 5 * u, h * 0.295, 9 * u)
    glow.addColorStop(0, 'rgba(255,220,170,0.9)')
    glow.addColorStop(0.2, 'rgba(255,200,140,0.3)')
    glow.addColorStop(1, 'rgba(255,200,140,0)')
    ctx.fillStyle = glow
    ctx.fillRect(x - 6 * u, h * 0.2, 22 * u, 20 * u)
  }

  // Birds.
  ctx.strokeStyle = '#14161c'
  ctx.lineWidth = Math.max(1, 0.35 * u)
  for (let i = 0; i < 4; i++) {
    const bx = mod(t * (9 + i * 2) * u + i * 60 * u - cam * 0.3, w + 40 * u) - 20 * u
    const by = h * (0.18 + i * 0.05) + Math.sin(t * 2 + i) * 2 * u
    const flap = Math.sin(t * 9 + i * 2) * 1.6 * u
    ctx.beginPath()
    ctx.moveTo(bx - 2.5 * u, by - flap)
    ctx.lineTo(bx, by)
    ctx.lineTo(bx + 2.5 * u, by - flap)
    ctx.stroke()
  }

  // Foreground grass — fastest layer.
  const gs = 2.6 * u
  const goff = cam * L.grass
  const gf = Math.floor(goff / gs) - 1
  ctx.fillStyle = '#050608'
  ctx.beginPath()
  ctx.moveTo(0, h)
  for (let i = gf; i < gf + Math.ceil(w / gs) + 2; i++) {
    const x = i * gs - goff
    const hh = (6 + hash(i * 37) * 12 + (hash(i * 3) > 0.93 ? 10 : 0)) * u
    ctx.lineTo(x, h - 2 * u)
    ctx.lineTo(x + gs * 0.4 + hash(i) * u, h - hh)
  }
  ctx.lineTo(w, h)
  ctx.closePath()
  ctx.fill()
}
