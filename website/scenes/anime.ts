import { create2DScene, hash, mod } from './draw2d'
import type { Arrow, DemoScene, ViewTime } from './types'

/**
 * An original hand-drawn-style scene: the camera tracks a running character
 * while parallax layers pan behind. The character is animated "on threes"
 * (8 drawings per second). The camera pan follows tCam; the drawing follows
 * tContent — a real source frame — so generated frames never morph poses.
 */

const PAN = 26 // background pan speed, in units of H/100 per second
const DRAWINGS_PER_SEC = 8
const LINE = '#2a2433'

const LAYERS = {
  clouds: 0.12,
  mountains: 0.22,
  hills: 0.4,
  town: 0.65,
  ground: 1,
  grass: 1.35,
}

// [thighF, kneeF, thighB, kneeB, armF, elbowF, armB, elbowB, bob, lean]
const POSES: number[][] = [
  [0.75, -0.25, -0.65, -1.35, -0.75, 1.5, 0.85, 1.6, 0, 0.2],
  [0.2, -1.45, -0.1, -0.35, -0.2, 1.4, 0.3, 1.5, -1.6, 0.26],
  [-0.65, -1.35, 0.75, -0.25, 0.85, 1.6, -0.75, 1.5, 0, 0.2],
  [-0.1, -0.35, 0.2, -1.45, 0.3, 1.5, -0.2, 1.4, -1.6, 0.26],
]

function poseIndex(t: number) {
  return mod(Math.floor(t * DRAWINGS_PER_SEC + 1e-7), POSES.length)
}

export function createAnimeScene(): DemoScene {
  return create2DScene({
    options: { blend: false },
    draw(ctx, w, h, v: ViewTime, srcFps, options) {
      const u = h / 100
      const cam = v.tCam * PAN * u
      drawSky(ctx, w, h)
      drawClouds(ctx, w, h, u, cam * LAYERS.clouds + v.tCam * 3 * u)
      drawMountains(ctx, w, h, u, cam * LAYERS.mountains)
      drawHills(ctx, w, h, u, cam * LAYERS.hills)
      drawTown(ctx, w, h, u, cam * LAYERS.town)
      drawGround(ctx, w, h, u, cam * LAYERS.ground)

      const cx = w * 0.44
      const cy = h * 0.79
      const a = poseIndex(v.tContent)
      if (options.blend) {
        // Teaching aid: what a naive per-pixel blend would do to the drawing.
        const b = poseIndex(v.tContent + 1 / srcFps)
        const f = Math.max(0, Math.min(1, (v.tCam - v.tContent) * srcFps))
        if (a !== b && f > 0.001) {
          ctx.globalAlpha = 1 - f
          drawCharacter(ctx, cx, cy, u, POSES[a], a)
          ctx.globalAlpha = f
          drawCharacter(ctx, cx, cy, u, POSES[b], b)
          ctx.globalAlpha = 1
        } else drawCharacter(ctx, cx, cy, u, POSES[a], a)
      } else {
        drawCharacter(ctx, cx, cy, u, POSES[a], a)
      }
      drawGrass(ctx, w, h, u, cam * LAYERS.grass)
    },
    vectors(tA, tB, w, h) {
      const u = h / 100
      const dPan = (tB - tA) * PAN * u
      const out: Arrow[] = []
      const step = Math.max(28, w / 26)
      for (let y = step / 2; y < h; y += step) {
        for (let x = step / 2; x < w; x += step) {
          const yf = y / h
          // The tracked character stays put on screen.
          if (Math.abs(x - w * 0.44) < 11 * u && yf > 0.5 && yf < 0.82) {
            out.push({ x, y, dx: 0, dy: 0 })
            continue
          }
          const layer =
            yf < 0.3 ? LAYERS.clouds : yf < 0.48 ? LAYERS.mountains : yf < 0.58 ? LAYERS.hills : yf < 0.72 ? LAYERS.town : yf < 0.9 ? LAYERS.ground : LAYERS.grass
          const extra = yf < 0.3 ? (tB - tA) * 3 * u : 0
          out.push({ x, y, dx: -(dPan * layer + extra), dy: 0 })
        }
      }
      return out
    },
  })
}

function drawSky(ctx: CanvasRenderingContext2D, w: number, h: number) {
  ctx.fillStyle = '#7fb2e5'
  ctx.fillRect(0, 0, w, h)
  ctx.fillStyle = '#9cc5ec'
  ctx.fillRect(0, h * 0.22, w, h * 0.3)
  ctx.fillStyle = '#c4dcf2'
  ctx.fillRect(0, h * 0.36, w, h * 0.2)
}

function drawClouds(ctx: CanvasRenderingContext2D, w: number, h: number, u: number, off: number) {
  const spacing = 70 * u
  const first = Math.floor(off / spacing) - 1
  for (let i = first; i < first + Math.ceil(w / spacing) + 3; i++) {
    const x = i * spacing - off + hash(i * 3) * 20 * u
    const y = 8 * u + hash(i * 7) * 16 * u
    const s = (0.7 + hash(i * 11) * 0.7) * u
    const puffs = [
      [0, 0, 9],
      [10, -4, 11],
      [22, 0, 9],
      [-9, 3, 6],
      [31, 3, 6],
    ]
    ctx.fillStyle = '#ffffff'
    ctx.beginPath()
    for (const [px, py, r] of puffs) {
      ctx.moveTo(x + px * s + r * s, y + py * s)
      ctx.arc(x + px * s, y + py * s, r * s, 0, Math.PI * 2)
    }
    ctx.fill()
    ctx.fillStyle = '#dbe7f5'
    ctx.fillRect(x - 15 * s, y + 4 * s, 52 * s, 5 * s)
  }
}

function ridge(i: number, seed: number) {
  return hash(i * 17 + seed)
}

function drawMountains(ctx: CanvasRenderingContext2D, w: number, h: number, u: number, off: number) {
  const seg = 36 * u
  const base = h * 0.56
  const first = Math.floor(off / seg) - 1
  ctx.beginPath()
  ctx.moveTo(-10, base)
  const peaks: [number, number][] = []
  for (let i = first; i < first + Math.ceil(w / seg) + 3; i++) {
    const x = i * seg - off
    const y = base - (14 + ridge(i, 1) * 22) * u
    peaks.push([x, y])
    ctx.lineTo(x, y)
    ctx.lineTo(x + seg / 2, base - (6 + ridge(i, 2) * 9) * u)
  }
  ctx.lineTo(w + 10, base)
  ctx.closePath()
  ctx.fillStyle = '#7593bd'
  ctx.fill()
  // Snow caps.
  ctx.fillStyle = '#eef3fb'
  for (const [x, y] of peaks) {
    ctx.beginPath()
    ctx.moveTo(x, y)
    ctx.lineTo(x - 4 * u, y + 5 * u)
    ctx.lineTo(x - 1 * u, y + 4 * u)
    ctx.lineTo(x + 1.5 * u, y + 6 * u)
    ctx.lineTo(x + 4.5 * u, y + 5 * u)
    ctx.closePath()
    ctx.fill()
  }
}

function drawHills(ctx: CanvasRenderingContext2D, w: number, h: number, u: number, off: number) {
  const base = h * 0.62
  ctx.fillStyle = '#6fa77a'
  ctx.beginPath()
  ctx.moveTo(0, h)
  for (let x = 0; x <= w + 8; x += 8) {
    const X = x + off
    const y = base - (Math.sin(X / (22 * u)) * 3 + Math.sin(X / (9 * u) + 1) * 1.5 + 4) * u
    ctx.lineTo(x, y)
  }
  ctx.lineTo(w, h)
  ctx.closePath()
  ctx.fill()
}

function drawTown(ctx: CanvasRenderingContext2D, w: number, h: number, u: number, off: number) {
  const spacing = 19 * u
  const base = h * 0.72
  const first = Math.floor(off / spacing) - 1
  ctx.lineWidth = Math.max(1, 0.35 * u)
  ctx.strokeStyle = LINE
  ctx.lineJoin = 'round'
  for (let i = first; i < first + Math.ceil(w / spacing) + 3; i++) {
    const r = hash(i * 29 + 3)
    if (r < 0.18) {
      // Tree.
      const x = i * spacing - off + 8 * u
      ctx.fillStyle = '#4f8a5c'
      ctx.beginPath()
      ctx.arc(x, base - 9 * u, 5.5 * u, 0, Math.PI * 2)
      ctx.fill()
      ctx.stroke()
      ctx.fillStyle = '#6b4a3a'
      ctx.fillRect(x - 0.8 * u, base - 4 * u, 1.6 * u, 4 * u)
      continue
    }
    const x = i * spacing - off + hash(i * 5) * 3 * u
    const bw = (12 + hash(i * 13) * 5) * u
    const bh = (9 + hash(i * 19) * 12) * u
    const top = base - bh
    ctx.fillStyle = hash(i * 23) > 0.5 ? '#efe3cc' : '#e5d7c0'
    ctx.fillRect(x, top, bw, bh)
    ctx.strokeRect(x, top, bw, bh)
    // Roof.
    ctx.fillStyle = hash(i * 31) > 0.5 ? '#c85a4b' : '#4d6b95'
    ctx.beginPath()
    ctx.moveTo(x - 1.5 * u, top)
    ctx.lineTo(x + bw / 2, top - 5.5 * u)
    ctx.lineTo(x + bw + 1.5 * u, top)
    ctx.closePath()
    ctx.fill()
    ctx.stroke()
    // Windows.
    ctx.fillStyle = '#3d4a66'
    for (let wy = top + 2.5 * u; wy < base - 4 * u; wy += 4.5 * u) {
      for (let wx = x + 2 * u; wx < x + bw - 3 * u; wx += 4.2 * u) {
        ctx.fillRect(wx, wy, 2 * u, 2.4 * u)
      }
    }
  }
}

function drawGround(ctx: CanvasRenderingContext2D, w: number, h: number, u: number, off: number) {
  const top = h * 0.72
  ctx.fillStyle = '#8cc07a'
  ctx.fillRect(0, top, w, h - top)
  ctx.fillStyle = '#ddc79c'
  ctx.fillRect(0, h * 0.77, w, h * 0.06)
  ctx.strokeStyle = LINE
  ctx.lineWidth = Math.max(1, 0.35 * u)
  ctx.beginPath()
  ctx.moveTo(0, h * 0.77)
  ctx.lineTo(w, h * 0.77)
  ctx.moveTo(0, h * 0.83)
  ctx.lineTo(w, h * 0.83)
  ctx.stroke()
  // Path stones.
  ctx.fillStyle = '#c4ab7f'
  const sp = 9 * u
  const first = Math.floor(off / sp) - 1
  for (let i = first; i < first + Math.ceil(w / sp) + 2; i++) {
    const x = i * sp - off
    ctx.fillRect(x, h * 0.795 + hash(i) * 1.5 * u, 3 * u, 0.8 * u)
  }
  // Utility poles + wires.
  const ps = 64 * u
  const pf = Math.floor(off / ps) - 1
  const poles: number[] = []
  for (let i = pf; i < pf + Math.ceil(w / ps) + 3; i++) poles.push(i * ps - off + 20 * u)
  ctx.strokeStyle = LINE
  ctx.lineWidth = Math.max(1, 0.3 * u)
  for (let k = 0; k < poles.length - 1; k++) {
    for (const dy of [0, 2.5]) {
      ctx.beginPath()
      const y0 = h * 0.4 + dy * u
      ctx.moveTo(poles[k], y0)
      ctx.quadraticCurveTo((poles[k] + poles[k + 1]) / 2, y0 + 5 * u, poles[k + 1], y0)
      ctx.stroke()
    }
  }
  for (const x of poles) {
    ctx.fillStyle = '#5a4a44'
    ctx.fillRect(x - 0.9 * u, h * 0.38, 1.8 * u, h * 0.4)
    ctx.strokeRect(x - 0.9 * u, h * 0.38, 1.8 * u, h * 0.4)
    ctx.fillRect(x - 5 * u, h * 0.4, 10 * u, 1 * u)
    ctx.strokeRect(x - 5 * u, h * 0.4, 10 * u, 1 * u)
  }
}

function drawGrass(ctx: CanvasRenderingContext2D, w: number, h: number, u: number, off: number) {
  const sp = 7 * u
  const first = Math.floor(off / sp) - 1
  ctx.fillStyle = '#3f7a4d'
  ctx.strokeStyle = LINE
  ctx.lineWidth = Math.max(1, 0.3 * u)
  for (let i = first; i < first + Math.ceil(w / sp) + 2; i++) {
    const x = i * sp - off
    const hh = (4 + hash(i * 41) * 7) * u
    ctx.beginPath()
    ctx.moveTo(x, h)
    ctx.lineTo(x + 1.5 * u, h - hh)
    ctx.lineTo(x + 3 * u, h)
    ctx.closePath()
    ctx.fill()
    ctx.stroke()
  }
}

function limb(ctx: CanvasRenderingContext2D, x: number, y: number, a1: number, l1: number, a2: number, l2: number, width: number, color: string) {
  // Angles measured from straight down; positive swings forward (right).
  const kx = x + Math.sin(a1) * l1
  const ky = y + Math.cos(a1) * l1
  const fx = kx + Math.sin(a1 + a2) * l2
  const fy = ky + Math.cos(a1 + a2) * l2
  ctx.lineCap = 'round'
  ctx.lineJoin = 'round'
  ctx.strokeStyle = LINE
  ctx.lineWidth = width + 2.2
  ctx.beginPath()
  ctx.moveTo(x, y)
  ctx.lineTo(kx, ky)
  ctx.lineTo(fx, fy)
  ctx.stroke()
  ctx.strokeStyle = color
  ctx.lineWidth = width
  ctx.stroke()
  return { fx, fy }
}

function drawCharacter(ctx: CanvasRenderingContext2D, cx: number, groundY: number, u: number, p: number[], idx: number) {
  const [thF, knF, thB, knB, arF, elF, arB, elB, bob, lean] = p
  const s = u * 1.05
  const hipX = cx
  const hipY = groundY - 17 * s + -bob * s * 0.6
  const shX = hipX + Math.sin(lean) * 13 * s
  const shY = hipY - Math.cos(lean) * 13 * s

  // Back limbs.
  limb(ctx, shX, shY + 1 * s, arB, 6.5 * s, elB, 6 * s, 2.3 * s, '#e6b994')
  limb(ctx, hipX, hipY, thB, 8.5 * s, knB, 8.5 * s, 3.2 * s, '#26304f')

  // Scarf — trails behind, flutter differs per drawing.
  const flutter = [0, 2.2, -1.2, 1.4][idx]
  ctx.fillStyle = '#e2493a'
  ctx.strokeStyle = LINE
  ctx.lineWidth = Math.max(1, 0.35 * u)
  ctx.beginPath()
  ctx.moveTo(shX - 1 * s, shY - 1.2 * s)
  ctx.quadraticCurveTo(shX - 9 * s, shY - 3 * s + flutter * s, shX - 17 * s, shY - 1 * s + flutter * 1.6 * s)
  ctx.lineTo(shX - 15.5 * s, shY + 2.4 * s + flutter * 1.2 * s)
  ctx.quadraticCurveTo(shX - 8 * s, shY + 1.4 * s - flutter * 0.4 * s, shX - 0.5 * s, shY + 1.6 * s)
  ctx.closePath()
  ctx.fill()
  ctx.stroke()

  // Torso.
  ctx.lineCap = 'round'
  ctx.strokeStyle = LINE
  ctx.lineWidth = 6.4 * s
  ctx.beginPath()
  ctx.moveTo(hipX, hipY)
  ctx.lineTo(shX, shY)
  ctx.stroke()
  ctx.strokeStyle = '#f5f3ee'
  ctx.lineWidth = 4.6 * s
  ctx.stroke()

  // Head.
  const hx = shX + Math.sin(lean) * 5.5 * s
  const hy = shY - 5.2 * s
  ctx.fillStyle = '#f2cba8'
  ctx.lineWidth = Math.max(1, 0.4 * u)
  ctx.beginPath()
  ctx.arc(hx, hy, 4.4 * s, 0, Math.PI * 2)
  ctx.fill()
  ctx.stroke()
  // Hair — spiky, swept back.
  ctx.fillStyle = '#2d2538'
  ctx.beginPath()
  ctx.moveTo(hx + 4.2 * s, hy - 1 * s)
  ctx.quadraticCurveTo(hx + 2 * s, hy - 6.4 * s, hx - 3 * s, hy - 4.6 * s)
  ctx.lineTo(hx - 8 * s, hy - 4.8 * s + (idx % 2) * s)
  ctx.lineTo(hx - 5 * s, hy - 2.4 * s)
  ctx.lineTo(hx - 8.4 * s, hy - 0.6 * s - (idx % 2) * s)
  ctx.lineTo(hx - 4 * s, hy + 1 * s)
  ctx.lineTo(hx - 2.4 * s, hy - 1.2 * s)
  ctx.quadraticCurveTo(hx + 1 * s, hy - 2.6 * s, hx + 4.2 * s, hy - 1 * s)
  ctx.closePath()
  ctx.fill()
  ctx.stroke()
  // Eye.
  ctx.fillStyle = LINE
  ctx.fillRect(hx + 2 * s, hy - 0.4 * s, 0.9 * s, 1.6 * s)

  // Front limbs.
  limb(ctx, hipX, hipY, thF, 8.5 * s, knF, 8.5 * s, 3.4 * s, '#2e3a5e')
  limb(ctx, shX, shY + 1 * s, arF, 6.5 * s, elF, 6 * s, 2.4 * s, '#f2cba8')
}
