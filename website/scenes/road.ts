import { create2DScene, hash, mod } from './draw2d'

// A side-scrolling postcard. Work on a small pixel grid, then enlarge with
// nearest-neighbour sampling. Both views sample the same deterministic world.
const height = 180
const ink = '#2e2047'
const cream = '#fff8cf'
type Brush = CanvasRenderingContext2D

function rect(g: Brush, color: string, x: number, y: number, w: number, h: number) {
  g.fillStyle = color
  g.fillRect(Math.round(x), Math.round(y), Math.round(w), Math.round(h))
}

function oval(g: Brush, color: string, cx: number, cy: number, rx: number, ry = rx) {
  for (let i = -ry; i <= ry; i++) {
    const dx = Math.floor(rx * Math.sqrt(1 - (i / (ry + 0.2)) ** 2))
    rect(g, color, cx - dx, cy + i, 2 * dx + 1, 1)
  }
}

function wash(g: Brush, w: number, top: number, bottom: number, colors: string[]) {
  const gradient = g.createLinearGradient(0, top, 0, bottom)
  colors.forEach((c, i) => gradient.addColorStop(i / (colors.length - 1), c))
  g.fillStyle = gradient
  g.fillRect(0, top, w, bottom - top)
}

function cloud(g: Brush, x: number, y: number, size: number, seed: number) {
  // Lit upper edges and long wind-streaked shadows.
  for (let layer = 0; layer < 3; layer++) {
    const color = ['#fff1bf', '#ffbc9e', '#ef8f9e'][layer]
    for (let j = 0; j < 19; j++) {
      const k = hash(seed + j)
      const r = Math.round(size * (0.32 + k * 0.64) * Math.sin((Math.PI * j) / 19))
      const cx = x + (j - 9) * size * 0.32 - layer * 2
      for (let i = layer * 3; i < r; i++) {
        const dx = Math.floor(Math.sqrt(r * r - i * i) * 1.6)
        rect(g, color, cx - dx, y - i + layer * 3, dx * 2, 1)
      }
    }
  }
  for (let i = 0; i < 10; i++) {
    rect(g, '#ffccab', x + size * (hash(seed + i) * 7 - 4), y + 2 + hash(seed - i) * 5, 2 + hash(i) * size, 1)
  }
}

function landscape(g: Brush, w: number) {
  wash(g, w, 0, 99, ['#8063c2', '#df86b9', '#ffa087', '#ffce83', '#fff1ad'])
  const sun = Math.round(w * 0.65)
  const glow = g.createRadialGradient(sun, 65, 24, sun, 65, 87)
  glow.addColorStop(0, '#ffed85aa')
  glow.addColorStop(1, '#ffad7d00')
  g.fillStyle = glow
  g.fillRect(0, 0, w, 98)
  oval(g, '#fff8ba', sun, 65, 28)
  for (let i = 0; i < w / 3; i++) {
    const x = hash(i) * w
    const y = hash(i + 64) * 59
    rect(g, '#fff6ce99', x, y, 1, 1)
    if (i % 11 === 0) {
      rect(g, cream, x - 1, y, 3, 1)
      rect(g, cream, x, y - 2, 1, 5)
    }
  }
  cloud(g, w * 0.06, 55, 36, 21)
  cloud(g, w * 0.31, 64, 17, 11)
  cloud(g, w * 0.98, 43, 28, 72)
  cloud(g, w * 0.85, 64, 13, 38)
  for (let i = 0; i < 50; i++) {
    rect(g, '#ffdaa0', hash(i + 100) * w, 67 + hash(i) * 25, 3 + hash(i + 66) * 30, 1)
  }
  wash(g, w, 98, 137, ['#fea17e', '#ea829e', '#855aa4', '#555098'])
  for (let i = 0; i < w * 2; i++) {
    const x = hash(6 * i) * w
    const y = 98 + hash(6 * i + 1) * 38
    const lit = Math.abs(x - sun) < hash(i + 4) * (y - 60)
    rect(g, lit ? '#ffda80' : '#ffd2ac77', x, y, hash(i + 3) * 11, 1)
    if (lit) rect(g, cream, x, y, 3, 1)
  }
  // The two shores frame a sunlit gap in the bay.
  for (let layer = 0; layer < 3; layer++) {
    const bottom = 98 + layer * 5
    const color = ['#bc719c', '#845c9f', '#564887'][layer]
    for (let x = 0; x < w; x++) {
      const edge = Math.min(1, Math.abs(x - sun) / (w * 0.44))
      const k = x + layer * 128
      const ridge = 10 * Math.sin(k / 27) + 5 * Math.sin(k / 11) + 2 * Math.sin(k / 3.5)
      const h = Math.round((40 + ridge) * edge - layer * 7 - 5 + hash(k) * 2)
      if (h <= 0) continue
      rect(g, color, x, bottom - h, 1, h)
      if (x % 4 === 0) rect(g, color, x, bottom + hash(k) * 3, 4 + hash(k) * 12, 1)
      if (layer === 2 && x % 6 === 0) {
        const y = bottom - h - Math.floor(hash(x) * 11)
        rect(g, color, x, y, 6, bottom - y)
        rect(g, '#ffb67f', x + 1, y + 2, 2, 1)
      }
    }
  }
  const tower = Math.round(w * 0.845)
  oval(g, '#443772', tower + 17, 109, 42, 6)
  rect(g, '#b274a0', tower - 21, 114, 84, 2)
  for (let i = 0; i < 32; i++) {
    const r = 3 + Math.floor(i / 9)
    const red = i >= 10 && i < 19
    rect(g, red ? '#fc584b' : cream, tower - r, 77 + i, r * 2, 1)
    rect(g, red ? '#b03a67' : '#b881a2', tower + 1, 77 + i, r, 1)
  }
  rect(g, ink, tower - 7, 76, 15, 2)
  rect(g, ink, tower - 4, 69, 9, 7)
  rect(g, '#fff38d', tower - 3, 70, 6, 5)
  rect(g, ink, tower, 61, 1, 8)
  for (let i = 0; i < 6; i++) rect(g, '#713254', tower - i, 64 + i, i * 2 + 1, 1)
  for (let i = 0; i < 5; i++) {
    const x = tower + 9 + i * 8
    const y = 98 - Math.round(hash(i) * 12)
    rect(g, '#443772', x, y, 3, 109 - y)
    oval(g, '#443772', x + 1, y, 3, 8)
  }
  for (let i = 0; i < 4; i++) rect(g, ink, tower - 2, 81 + i * 7, 2, 3)
}

function roadster(g: Brush, x: number, y: number, t: number) {
  g.save()
  g.translate(Math.round(x), y)
  const box = (c: string, a: number, b: number, w: number, h: number) => rect(g, c, a, b, w, h)
  const red = '#ff463e'
  const dark = '#b42150'
  const gold = '#ffac44'
  oval(g, '#342449', 1, 1, 49, 3)
  const bounce = Math.round(Math.sin(t * 12) * 0.65)
  g.save()
  g.translate(0, bounce)
  // Scarf blowing behind the passenger.
  for (let i = 0; i < 36; i++) {
    const yy = -23 - i / 5 + (Math.sin(i / 4 - t * 12) * i) / 18
    box(i % 7 < 2 ? '#ffc249' : red, -4 - i, yy, 1, 4)
  }
  // Cat, ears, cheeks, paws.
  oval(g, ink, -4, -29, 11, 9)
  oval(g, '#fff3cf', -4, -29, 9, 8)
  for (const ear of [-13, -1]) {
    for (let i = 0; i <= 7; i++) {
      box(ink, ear, i - 43, i + 2, 1)
      if (i >= 3) box('#ffac91', ear + 2, i - 43, i - 2, 1)
    }
  }
  box('#fff3cf', -11, -36, 15, 4)
  box(ink, -4, -32, 2, 4)
  box(ink, 3, -32, 2, 4)
  box(ink, 0, -28, 2, 1)
  box('#ff9c81', -8, -28, 3, 2)
  box(ink, -18, -29, 5, 1)
  box(ink, -17, -26, 5, 1)
  box(red, -12, -22, 15, 3)
  box(ink, 9, -23, 3, 7)
  box(cream, 5, -22, 4, 4)
  // Windscreen and spoiler.
  for (let i = 0; i < 11; i++) {
    box('#66c7da', 14 + i, -29 + i, 3, 1)
    box(ink, 17 + i, -29 + i, 2, 1)
  }
  box(ink, -46, -26, 16, 4)
  box(red, -45, -25, 14, 2)
  box(ink, -39, -22, 4, 5)
  box(ink, -44, -19, 76, 15)
  box(ink, -46, -15, 90, 11)
  box(ink, -42, -21, 25, 3)
  box(ink, 29, -17, 10, 3)
  box(ink, 42, -12, 5, 8)
  box(dark, -44, -14, 89, 8)
  box(red, -42, -17, 75, 7)
  box(red, -40, -19, 22, 4)
  box(red, 31, -14, 11, 4)
  box(gold, -41, -19, 21, 2)
  box('#ffe592', -18, -18, 47, 2)
  box(gold, 29, -16, 9, 2)
  box(ink, -14, -15, 1, 7)
  box(ink, -11, -15, 5, 1)
  box(ink, 14, -14, 1, 6)
  box(ink, -44, -14, 7, 4)
  box('#ff773e', -44, -13, 5, 2)
  box(cream, 36, -13, 7, 3)
  box(cream, -17, -9, 34, 1)
  box(ink, 39, -7, 8, 2)
  box(ink, -45, -7, 7, 2)
  box(ink, -17, -6, 36, 2)
  g.restore()
  for (const wheel of [-26, 27]) {
    oval(g, ink, wheel, -7, 8)
    oval(g, '#786197', wheel, -7, 5)
    oval(g, '#ffcc88', wheel, -7, 4)
    for (let i = 0; i < 4; i++) {
      const angle = t * 14 + (i * Math.PI) / 2
      box(ink, wheel + Math.cos(angle) * 3 - 1, -8 + Math.sin(angle) * 3, 2, 2)
    }
    box(ink, wheel - 1, -8, 2, 2)
  }
  g.restore()
}

export function createRoadScene() {
  const sky = document.createElement('canvas')
  const frame = document.createElement('canvas')
  const g = frame.getContext('2d')
  return create2DScene({
    maxDpr: 1,
    draw(ctx, w, h, { tCam: t }) {
      if (!g) return
      const width = Math.ceil((w / h) * height)
      if (frame.width !== width || frame.height !== height) {
        sky.width = frame.width = width
        sky.height = frame.height = height
        const sg = sky.getContext('2d')
        if (sg) landscape(sg, width)
      }
      g.drawImage(sky, 0, 0)
      for (let i = 0; i < 6; i++) {
        const x = mod(width * 0.43 + i * 9 - t * 5, width + 16) - 8
        const y = 37 + hash(i) * 16
        const wing = Math.round(Math.sin(t * 4 + i))
        rect(g, ink, x, y, 2, 1)
        rect(g, ink, x - 2, y - 1 + wing, 2, 1)
        rect(g, ink, x + 2, y - 1 + wing, 2, 1)
      }
      for (let i = 0; i < width / 5; i++) {
        rect(g, '#ffdd95', mod(hash(i) * width - t * 8, width), 101 + hash(i + 45) * 30, hash(i + 33) * 7, 1)
      }
      for (let x = -mod(t * 74, 36); x < width; x += 36) {
        rect(g, '#483568', x, 126, 4, 14)
        rect(g, '#fda47d', x, 126, 2, 13)
      }
      rect(g, '#58447d', 0, 125, width, 4)
      rect(g, '#ffcca0', 0, 125, width, 1)
      rect(g, '#392852', 0, 138, width, 42)
      rect(g, '#836195', 0, 139, width, 17)
      rect(g, '#ffaf86', 0, 139, width, 2)
      rect(g, '#5f477c', 0, 154, width, 13)
      for (let x = -mod(t * 105, 68); x < width; x += 68) {
        rect(g, '#ffca8f', x, 160, 38, 2)
        rect(g, '#bc829c', x + 39, 144, 14, 1)
        rect(g, '#a26f98', x + 14, 150, 7, 1)
      }
      roadster(g, width * 0.31 + Math.sin(t * 1.2) * 6, width < 300 ? 148 : 155, t)
      for (let x = -mod(t * 145, 72); x < width; x += 72) {
        for (let i = 0; i < 36; i++) {
          const y = 164 + hash(i) * 10
          rect(g, ink, x + i * 2, y, 3, 16)
          if (i % 3 === 0) rect(g, i % 2 ? '#ff884a' : '#ef4f75', x + i * 2, y + 1, 3, 2)
          if (i % 4 === 0) rect(g, '#895196', x + i * 2, y + 5, 2, 4)
        }
      }
      ctx.imageSmoothingEnabled = false
      ctx.drawImage(frame, 0, 0, w, h)
    },
  })
}
