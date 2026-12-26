import * as THREE from 'three'
import { hash, mod } from './draw2d'
import type { Arrow, DemoScene, RenderArgs } from './types'
import { webglAvailable } from './webgl'

/**
 * "Transit" — an original procedural corridor: a camera flies between
 * textured towers, through rotating gates, past near pillars, while pods
 * cross its path. Every object is a pure function of time, so the original
 * and generated sides can be rendered at different instants of one timeline.
 */

const SPEED = 9 // world units per second, forward
const PERIOD = 168 // world wrap length
const BG = 0x08090b

function cameraAt(t: number) {
  const z = -t * SPEED
  const x = Math.sin(t * 0.33) * 2.4
  const y = 2.3 + Math.sin(t * 0.52) * 0.35
  const lx = x * 0.4 + Math.sin(t * 0.33 + 0.9) * 3.2
  const ly = 2.1 + Math.sin(t * 0.41) * 0.5
  return { pos: new THREE.Vector3(x, y, z), look: new THREE.Vector3(lx, ly, z - 24), roll: Math.sin(t * 0.33 + 0.5) * 0.035 }
}

function wrapZ(z0: number, camZ: number) {
  // Keep objects in (camZ - PERIOD + 12, camZ + 12].
  return camZ + 12 - mod(camZ + 12 - z0, PERIOD)
}

function makeCanvas(w: number, h: number, paint: (g: CanvasRenderingContext2D) => void) {
  const c = document.createElement('canvas')
  c.width = w
  c.height = h
  const g = c.getContext('2d')
  if (g) paint(g)
  const tex = new THREE.CanvasTexture(c)
  tex.colorSpace = THREE.SRGBColorSpace
  tex.anisotropy = 4
  return tex
}

function windowTexture(seed: number) {
  return makeCanvas(128, 128, (g) => {
    g.fillStyle = '#0c0e12'
    g.fillRect(0, 0, 128, 128)
    for (let r = 0; r < 16; r++) {
      for (let c = 0; c < 8; c++) {
        const h = hash(seed * 997 + r * 31 + c)
        const lit = h > 0.8
        g.fillStyle = lit ? (h > 0.993 ? 'rgba(166,255,203,0.8)' : `rgba(222,226,235,${0.1 + (h - 0.8) * 1.2})`) : '#13161a'
        g.fillRect(c * 16 + 5, r * 8 + 3, 7, 3)
      }
    }
  })
}

function stripeTexture() {
  const tex = makeCanvas(128, 64, (g) => {
    g.fillStyle = '#e9eaee'
    g.fillRect(0, 0, 128, 64)
    g.fillStyle = '#121418'
    for (let i = -64; i < 192; i += 16) {
      g.beginPath()
      g.moveTo(i, 0)
      g.lineTo(i + 8, 0)
      g.lineTo(i - 24, 64)
      g.lineTo(i - 32, 64)
      g.closePath()
      g.fill()
    }
    g.fillStyle = '#a6ffcb'
    g.fillRect(0, 26, 128, 6)
    g.fillStyle = '#121418'
    g.font = 'bold 12px monospace'
  })
  tex.wrapS = tex.wrapT = THREE.RepeatWrapping
  return tex
}

function skylineTexture() {
  const tex = makeCanvas(2048, 256, (g) => {
    g.clearRect(0, 0, 2048, 256)
    let x = 0
    let i = 0
    while (x < 2048) {
      const w = 18 + hash(i * 7 + 1) * 60
      const h = 40 + hash(i * 13 + 5) * 170
      g.fillStyle = '#0f1115'
      g.fillRect(x, 256 - h, w, h)
      g.fillStyle = 'rgba(200,205,215,0.10)'
      for (let yy = 256 - h + 6; yy < 250; yy += 9) {
        for (let xx = x + 3; xx < x + w - 4; xx += 7) {
          if (hash(Math.floor(xx * 3 + yy * 11 + i)) > 0.86) g.fillRect(xx, yy, 2, 2)
        }
      }
      x += w + 2 + hash(i * 3) * 10
      i++
    }
  })
  tex.wrapS = THREE.RepeatWrapping
  return tex
}

function boxWithScaledUV(w: number, h: number, d: number, tile = 4) {
  const geo = new THREE.BoxGeometry(w, h, d)
  const uv = geo.attributes.uv as THREE.BufferAttribute
  // Faces in BoxGeometry order: +x, -x, +y, -y, +z, -z (4 verts each).
  const dims: [number, number][] = [
    [d, h],
    [d, h],
    [w, d],
    [w, d],
    [w, h],
    [w, h],
  ]
  for (let f = 0; f < 6; f++) {
    for (let v = 0; v < 4; v++) {
      const idx = f * 4 + v
      uv.setXY(idx, uv.getX(idx) * (dims[f][0] / tile), uv.getY(idx) * (dims[f][1] / tile))
    }
  }
  return geo
}

interface Tower {
  group: THREE.Group
  x: number
  z0: number
  h: number
}
interface Pod {
  mesh: THREE.Mesh
  z0: number
  y: number
  v: number
  phase: number
  span: number
}
interface Gate {
  obj: THREE.Object3D
  z0: number
  spin: number
}

export function createHeroScene(): DemoScene {
  let renderer: THREE.WebGLRenderer | null = null
  const scene = new THREE.Scene()
  const camera = new THREE.PerspectiveCamera(58, 16 / 9, 0.1, 400)
  const disposables: { dispose(): void }[] = []
  const towers: Tower[] = []
  const pods: Pod[] = []
  const gates: Gate[] = []
  const pillars: { obj: THREE.Object3D; z0: number }[] = []
  let grid: THREE.LineSegments
  let skyline: THREE.Mesh
  let dust: THREE.Points
  const dustBase: Float32Array = new Float32Array(500 * 3)
  let W = 1
  let H = 1

  function build() {
    scene.background = new THREE.Color(BG)
    scene.fog = new THREE.Fog(BG, 18, 130)

    // Floor grid, snapped to camera so it is seamless.
    {
      const pts: number[] = []
      const cell = 4
      for (let x = -60; x <= 60; x += cell) pts.push(x, 0, 40, x, 0, -200)
      for (let z = 40; z >= -200; z -= cell) pts.push(-60, 0, z, 60, 0, z)
      const geo = new THREE.BufferGeometry()
      geo.setAttribute('position', new THREE.Float32BufferAttribute(pts, 3))
      const mat = new THREE.LineBasicMaterial({ color: 0x262a31 })
      grid = new THREE.LineSegments(geo, mat)
      scene.add(grid)
      disposables.push(geo, mat)

      // Accent lane lines.
      const lane = new THREE.BufferGeometry()
      lane.setAttribute('position', new THREE.Float32BufferAttribute([-4.5, 0.01, 40, -4.5, 0.01, -200, 4.5, 0.01, 40, 4.5, 0.01, -200], 3))
      const laneMat = new THREE.LineBasicMaterial({ color: 0x5f9a78 })
      const laneLines = new THREE.LineSegments(lane, laneMat)
      grid.add(laneLines)
      disposables.push(lane, laneMat)
    }

    // Skyline backdrop, follows the camera (only yaw reveals it moving).
    {
      const tex = skylineTexture()
      tex.repeat.set(2, 1)
      const mat = new THREE.MeshBasicMaterial({ map: tex, transparent: true, fog: false, depthWrite: false })
      skyline = new THREE.Mesh(new THREE.PlaneGeometry(900, 110), mat)
      skyline.renderOrder = -1
      scene.add(skyline)
      disposables.push(tex, mat, skyline.geometry)
    }

    // Towers.
    const texes = [windowTexture(1), windowTexture(2), windowTexture(3)]
    texes.forEach((t) => {
      t.wrapS = t.wrapT = THREE.RepeatWrapping
      disposables.push(t)
    })
    const faceMats = texes.map((map) => new THREE.MeshBasicMaterial({ map }))
    const edgeMat = new THREE.LineBasicMaterial({ color: 0x7a808b })
    disposables.push(...faceMats, edgeMat)
    for (let i = 0; i < 64; i++) {
      const side = i % 2 === 0 ? -1 : 1
      const w = 2.5 + hash(i * 5 + 1) * 4
      const d = 2.5 + hash(i * 5 + 2) * 4
      const h = 5 + Math.pow(hash(i * 5 + 3), 1.6) * 34
      const x = side * (8 + hash(i * 5 + 4) * 16 + w / 2)
      const z0 = -(i / 64) * PERIOD - hash(i * 9) * 4
      const geo = boxWithScaledUV(w, h, d)
      const mesh = new THREE.Mesh(geo, faceMats[i % 3])
      const eg = new THREE.EdgesGeometry(geo)
      const edges = new THREE.LineSegments(eg, edgeMat)
      const group = new THREE.Group()
      group.add(mesh, edges)
      mesh.position.y = edges.position.y = h / 2
      scene.add(group)
      disposables.push(geo, eg)
      towers.push({ group, x, z0, h })
    }

    // Near pillars — the fast foreground layer.
    {
      const geo = new THREE.BoxGeometry(0.28, 11, 0.28)
      const mat = new THREE.MeshBasicMaterial({ color: 0x1a1d22 })
      const eg = new THREE.EdgesGeometry(geo)
      const em = new THREE.LineBasicMaterial({ color: 0xc9ccd3 })
      disposables.push(geo, mat, eg, em)
      for (let i = 0; i < 28; i++) {
        const g = new THREE.Group()
        const m = new THREE.Mesh(geo, mat)
        const e = new THREE.LineSegments(eg, em)
        m.position.y = e.position.y = 5.5
        g.add(m, e)
        g.position.x = i % 2 === 0 ? -5.2 : 5.2
        scene.add(g)
        pillars.push({ obj: g, z0: -(i / 28) * PERIOD })
      }
    }

    // Gates — accent frames the camera flies through.
    {
      const mat = new THREE.MeshBasicMaterial({ color: 0xa6ffcb })
      const mat2 = new THREE.MeshBasicMaterial({ color: 0xe8e9ec })
      disposables.push(mat, mat2)
      for (let i = 0; i < 4; i++) {
        const frame = new THREE.Group()
        const W2 = 11
        const H2 = 7
        const t = 0.12
        const parts: [number, number, number, number, THREE.Material][] = [
          [W2, t, 0, H2 / 2, mat],
          [W2, t, 0, -H2 / 2, mat],
          [t, H2, -W2 / 2, 0, mat],
          [t, H2, W2 / 2, 0, mat],
          [W2 - 1.2, 0.04, 0, H2 / 2 - 0.5, mat2],
          [W2 - 1.2, 0.04, 0, -H2 / 2 + 0.5, mat2],
        ]
        for (const [w, h, x, y, m] of parts) {
          const geo = new THREE.BoxGeometry(w, h, 0.12)
          disposables.push(geo)
          const mesh = new THREE.Mesh(geo, m)
          mesh.position.set(x, y, 0)
          frame.add(mesh)
        }
        // Tick marks around the frame.
        for (let k = 0; k < 10; k++) {
          const geo = new THREE.BoxGeometry(0.06, 0.5, 0.06)
          disposables.push(geo)
          const tick = new THREE.Mesh(geo, mat2)
          tick.position.set(-W2 / 2 + 1 + k * ((W2 - 2) / 9), H2 / 2 + 0.45, 0)
          frame.add(tick)
        }
        scene.add(frame)
        gates.push({ obj: frame, z0: -20 - i * (PERIOD / 4), spin: (i % 2 ? -1 : 1) * 0.22 })
      }
    }

    // Pods — textured objects crossing the corridor fast.
    {
      const tex = stripeTexture()
      disposables.push(tex)
      const mat = new THREE.MeshBasicMaterial({ map: tex })
      const eg = new THREE.EdgesGeometry(new THREE.BoxGeometry(3.2, 1.3, 1.3))
      const em = new THREE.LineBasicMaterial({ color: 0xffffff })
      disposables.push(mat, eg, em)
      for (let i = 0; i < 9; i++) {
        const geo = new THREE.BoxGeometry(3.2, 1.3, 1.3)
        disposables.push(geo)
        const mesh = new THREE.Mesh(geo, mat)
        mesh.add(new THREE.LineSegments(eg, em))
        scene.add(mesh)
        pods.push({
          mesh,
          z0: -12 - i * (PERIOD / 9) - hash(i + 40) * 6,
          y: 3.4 + hash(i + 50) * 4,
          v: (i % 2 ? -1 : 1) * (13 + hash(i + 60) * 10),
          phase: hash(i + 70) * 80,
          span: 70,
        })
      }
    }

    // Dust — slow drifting points for depth.
    {
      for (let i = 0; i < 500; i++) {
        dustBase[i * 3] = (hash(i * 3 + 101) - 0.5) * 50
        dustBase[i * 3 + 1] = 0.3 + hash(i * 3 + 102) * 14
        dustBase[i * 3 + 2] = -hash(i * 3 + 103) * PERIOD
      }
      const geo = new THREE.BufferGeometry()
      geo.setAttribute('position', new THREE.Float32BufferAttribute(new Float32Array(500 * 3), 3))
      const mat = new THREE.PointsMaterial({ color: 0x9aa0aa, size: 0.07, sizeAttenuation: true })
      dust = new THREE.Points(geo, mat)
      scene.add(dust)
      disposables.push(geo, mat)
    }
  }

  function podX(p: Pod, t: number) {
    return mod(t * p.v + p.phase, p.span) - p.span / 2
  }

  function setTime(t: number) {
    const c = cameraAt(t)
    camera.position.copy(c.pos)
    camera.lookAt(c.look)
    camera.rotateZ(c.roll)
    const camZ = c.pos.z
    grid.position.z = Math.round(camZ / 4) * 4
    skyline.position.set(c.pos.x * 0.9, 38, camZ - 260)
    for (const tw of towers) tw.group.position.set(tw.x, 0, wrapZ(tw.z0, camZ))
    for (const p of pillars) p.obj.position.z = wrapZ(p.z0, camZ)
    for (const g of gates) {
      g.obj.position.set(0, 4.2, wrapZ(g.z0, camZ))
      g.obj.rotation.z = t * g.spin
    }
    for (const p of pods) {
      p.mesh.position.set(podX(p, t), p.y, wrapZ(p.z0, camZ))
      p.mesh.rotation.x = t * 1.3 + p.phase
    }
    const pos = dust.geometry.attributes.position as THREE.BufferAttribute
    for (let i = 0; i < 500; i++) {
      pos.setXYZ(
        i,
        dustBase[i * 3] + Math.sin(t * 0.3 + i) * 0.6,
        dustBase[i * 3 + 1] + Math.sin(t * 0.2 + i * 1.7) * 0.3,
        wrapZ(dustBase[i * 3 + 2], camZ),
      )
    }
    pos.needsUpdate = true
  }

  const proj = new THREE.Vector3()
  function toScreen(p: THREE.Vector3, out: { x: number; y: number; ok: boolean }) {
    proj.copy(p).project(camera)
    out.x = ((proj.x + 1) / 2) * W
    out.y = ((1 - proj.y) / 2) * H
    out.ok = proj.z > -1 && proj.z < 1 && Math.abs(proj.x) < 1.1 && Math.abs(proj.y) < 1.1
  }

  return {
    mount(canvas) {
      if (!webglAvailable()) return false
      try {
        renderer = new THREE.WebGLRenderer({ canvas, antialias: true, powerPreference: 'high-performance' })
      } catch {
        return false
      }
      renderer.setClearColor(BG)
      renderer.setScissorTest(true)
      build()
      return true
    },
    resize(w, h, dpr) {
      W = w
      H = h
      if (!renderer) return
      renderer.setPixelRatio(Math.min(dpr, 1.75))
      renderer.setSize(w, h, false)
      camera.aspect = w / Math.max(1, h)
      camera.fov = w / h < 1 ? 72 : 58
      camera.updateProjectionMatrix()
    },
    render(a: RenderArgs) {
      if (!renderer) return
      const split = Math.round(Math.max(0, Math.min(W, a.splitPx)))
      renderer.setViewport(0, 0, W, H)
      if (split > 0) {
        setTime(a.left.tCam)
        renderer.setScissor(0, 0, split, H)
        renderer.render(scene, camera)
      }
      if (split < W) {
        setTime(a.right.tCam)
        renderer.setScissor(split, 0, W - split, H)
        renderer.render(scene, camera)
      }
    },
    vectors(tA, tB) {
      const arrows: Arrow[] = []
      const pts: THREE.Vector3[] = []
      const ca = cameraAt(tA)
      const baseZ = Math.floor(ca.pos.z / 4) * 4
      for (let k = 1; k <= 12; k++) {
        for (let x = -16; x <= 16; x += 4) pts.push(new THREE.Vector3(x, 0, baseZ - k * 4))
      }
      setTime(tA)
      for (const tw of towers) {
        const z = tw.group.position.z
        if (z < ca.pos.z - 90 || z > ca.pos.z) continue
        for (let y = 2; y < tw.h; y += 5) pts.push(new THREE.Vector3(tw.x, y, z))
      }
      const A = { x: 0, y: 0, ok: false }
      const B = { x: 0, y: 0, ok: false }
      const projectPair = (pa: THREE.Vector3, pb: THREE.Vector3) => {
        setTime(tA)
        toScreen(pa, A)
        setTime(tB)
        toScreen(pb, B)
      }
      // Static world points: only the camera moves them.
      const sa: { x: number; y: number; ok: boolean }[] = []
      setTime(tA)
      for (const p of pts) {
        toScreen(p, A)
        sa.push({ ...A })
      }
      setTime(tB)
      pts.forEach((p, i) => {
        toScreen(p, B)
        if (sa[i].ok && B.ok) arrows.push(clampArrow(sa[i].x, sa[i].y, B.x - sa[i].x, B.y - sa[i].y))
      })
      // Moving pods.
      const camZ = ca.pos.z
      for (const p of pods) {
        const z = wrapZ(p.z0, camZ)
        projectPair(new THREE.Vector3(podX(p, tA), p.y, z), new THREE.Vector3(podX(p, tB), p.y, z))
        if (A.ok && B.ok) arrows.push(clampArrow(A.x, A.y, B.x - A.x, B.y - A.y))
      }
      return arrows
    },
    dispose() {
      disposables.forEach((d) => d.dispose())
      renderer?.dispose()
      renderer = null
    },
  }
}

function clampArrow(x: number, y: number, dx: number, dy: number): Arrow {
  const len = Math.hypot(dx, dy)
  const max = 70
  if (len > max) {
    dx = (dx / len) * max
    dy = (dy / len) * max
  }
  return { x, y, dx, dy }
}
