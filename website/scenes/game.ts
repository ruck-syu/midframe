import * as THREE from 'three'
import { hash } from './draw2d'
import type { Arrow, DemoScene, RenderArgs } from './types'
import { webglAvailable } from './webgl'

/**
 * An original first-person arena. Visitors look around by dragging and move
 * with WASD / arrow keys. Camera states are recorded against the simulation
 * clock so the original side can show the state at each source-frame instant
 * while the generated side shows in-between states — the same input history,
 * two cadences. Frame generation does not change how quickly input is read.
 */

interface CamState {
  t: number
  x: number
  z: number
  yaw: number
  pitch: number
}

const ARENA = 26

function tex(w: number, h: number, paint: (g: CanvasRenderingContext2D) => void, repeat = 1) {
  const c = document.createElement('canvas')
  c.width = w
  c.height = h
  const g = c.getContext('2d')
  if (g) paint(g)
  const t = new THREE.CanvasTexture(c)
  t.colorSpace = THREE.SRGBColorSpace
  t.wrapS = t.wrapT = THREE.RepeatWrapping
  t.repeat.set(repeat, repeat)
  t.anisotropy = 8
  return t
}

export function createGameScene(): DemoScene {
  let renderer: THREE.WebGLRenderer | null = null
  const scene = new THREE.Scene()
  const camera = new THREE.PerspectiveCamera(74, 16 / 9, 0.05, 200)
  const disposables: { dispose(): void }[] = []
  const drones: { obj: THREE.Object3D; r: number; speed: number; phase: number; y: number; cx: number; cz: number }[] = []
  const targets: { obj: THREE.Object3D; speed: number }[] = []
  const staticPts: THREE.Vector3[] = []
  let W = 1
  let H = 1

  // Live state + input.
  const live: CamState = { t: 0, x: 0, z: 12, yaw: 0, pitch: -0.04 }
  const keys = new Set<string>()
  let lastInput = -10
  let lookDX = 0
  let lookDY = 0
  let history: CamState[] = [{ ...live }]

  function build() {
    scene.background = new THREE.Color(0x0b0d10)
    scene.fog = new THREE.Fog(0x0b0d10, 25, 70)
    scene.add(new THREE.HemisphereLight(0xdfe6f0, 0x1a1d22, 1.6))
    const sun = new THREE.DirectionalLight(0xffffff, 1.4)
    sun.position.set(12, 20, 8)
    scene.add(sun)

    const floorTex = tex(256, 256, (g) => {
      g.fillStyle = '#1b1f25'
      g.fillRect(0, 0, 256, 256)
      g.fillStyle = '#20252c'
      g.fillRect(0, 0, 128, 128)
      g.fillRect(128, 128, 128, 128)
      g.strokeStyle = '#323843'
      g.lineWidth = 2
      g.strokeRect(1, 1, 254, 254)
      g.strokeStyle = '#2a2f37'
      g.lineWidth = 1
      g.beginPath()
      g.moveTo(128, 0)
      g.lineTo(128, 256)
      g.moveTo(0, 128)
      g.lineTo(256, 128)
      g.stroke()
    }, ARENA / 2)
    const floor = new THREE.Mesh(new THREE.PlaneGeometry(ARENA * 2, ARENA * 2), new THREE.MeshLambertMaterial({ map: floorTex }))
    floor.rotation.x = -Math.PI / 2
    scene.add(floor)
    disposables.push(floorTex, floor.geometry, floor.material as THREE.Material)

    // Walls with panel texture.
    const wallTex = tex(256, 128, (g) => {
      g.fillStyle = '#2a2f38'
      g.fillRect(0, 0, 256, 128)
      g.fillStyle = '#323844'
      for (let i = 0; i < 4; i++) g.fillRect(i * 64 + 4, 8, 56, 112)
      g.fillStyle = '#a6ffcb'
      g.fillRect(0, 96, 256, 3)
      g.fillStyle = '#1c2027'
      for (let i = 0; i < 4; i++) g.fillRect(i * 64 + 20, 30, 24, 6)
    })
    wallTex.repeat.set(10, 1)
    const wallMat = new THREE.MeshLambertMaterial({ map: wallTex })
    disposables.push(wallTex, wallMat)
    for (let i = 0; i < 4; i++) {
      const geo = new THREE.BoxGeometry(ARENA * 2, 6, 0.6)
      disposables.push(geo)
      const wall = new THREE.Mesh(geo, wallMat)
      const a = (i * Math.PI) / 2
      wall.position.set(Math.sin(a) * ARENA, 3, Math.cos(a) * ARENA)
      wall.rotation.y = a
      scene.add(wall)
    }

    // Crates.
    const crateTex = tex(128, 128, (g) => {
      g.fillStyle = '#6a5a44'
      g.fillRect(0, 0, 128, 128)
      g.strokeStyle = '#3d3326'
      g.lineWidth = 8
      g.strokeRect(4, 4, 120, 120)
      g.beginPath()
      g.moveTo(8, 8)
      g.lineTo(120, 120)
      g.stroke()
      g.fillStyle = '#e8c24a'
      g.fillRect(14, 56, 100, 16)
      g.fillStyle = '#1a1712'
      for (let i = 0; i < 6; i++) g.fillRect(16 + i * 18, 56, 8, 16)
    })
    const crateMat = new THREE.MeshLambertMaterial({ map: crateTex })
    const edgeMat = new THREE.LineBasicMaterial({ color: 0x0d0f12 })
    disposables.push(crateTex, crateMat, edgeMat)
    for (let i = 0; i < 22; i++) {
      const s = 1.2 + hash(i * 3) * 1.4
      const geo = new THREE.BoxGeometry(s, s, s)
      const eg = new THREE.EdgesGeometry(geo)
      disposables.push(geo, eg)
      const m = new THREE.Mesh(geo, crateMat)
      m.add(new THREE.LineSegments(eg, edgeMat))
      const a = hash(i * 7) * Math.PI * 2
      const r = 6 + hash(i * 11) * 16
      m.position.set(Math.cos(a) * r, s / 2, Math.sin(a) * r)
      m.rotation.y = hash(i * 13) * Math.PI
      scene.add(m)
      staticPts.push(m.position.clone().setY(s))
    }

    // Pillars.
    const pillarMat = new THREE.MeshLambertMaterial({ color: 0x8a909c })
    disposables.push(pillarMat)
    for (let i = 0; i < 8; i++) {
      const geo = new THREE.BoxGeometry(1.1, 6, 1.1)
      disposables.push(geo)
      const p = new THREE.Mesh(geo, pillarMat)
      const a = (i / 8) * Math.PI * 2 + 0.3
      p.position.set(Math.cos(a) * 14, 3, Math.sin(a) * 14)
      scene.add(p)
      for (const y of [1, 3, 5]) staticPts.push(new THREE.Vector3(p.position.x, y, p.position.z))
    }

    // Drones — moving objects.
    const droneMat = new THREE.MeshLambertMaterial({ color: 0xe9eaee, emissive: 0x111111 })
    const droneEdge = new THREE.LineBasicMaterial({ color: 0xa6ffcb })
    disposables.push(droneMat, droneEdge)
    for (let i = 0; i < 6; i++) {
      const geo = new THREE.OctahedronGeometry(0.55)
      const eg = new THREE.EdgesGeometry(geo)
      disposables.push(geo, eg)
      const d = new THREE.Mesh(geo, droneMat)
      d.add(new THREE.LineSegments(eg, droneEdge))
      scene.add(d)
      drones.push({ obj: d, r: 4 + hash(i * 5) * 9, speed: (i % 2 ? -1 : 1) * (0.5 + hash(i * 9) * 0.7), phase: hash(i * 3) * 6, y: 2 + hash(i * 17) * 2.5, cx: (hash(i * 19) - 0.5) * 16, cz: (hash(i * 23) - 0.5) * 16 })
    }

    // Spinning target boards.
    const targetTex = tex(128, 128, (g) => {
      g.fillStyle = '#f2f2f2'
      g.fillRect(0, 0, 128, 128)
      for (let r = 60; r > 0; r -= 12) {
        g.fillStyle = (r / 12) % 2 ? '#d8432f' : '#f2f2f2'
        g.beginPath()
        g.arc(64, 64, r, 0, Math.PI * 2)
        g.fill()
      }
    })
    const targetMat = new THREE.MeshLambertMaterial({ map: targetTex, side: THREE.DoubleSide })
    disposables.push(targetTex, targetMat)
    for (let i = 0; i < 4; i++) {
      const geo = new THREE.CircleGeometry(1, 32)
      disposables.push(geo)
      const tgt = new THREE.Mesh(geo, targetMat)
      const a = (i / 4) * Math.PI * 2 + 0.8
      tgt.position.set(Math.cos(a) * 22, 2.4, Math.sin(a) * 22)
      tgt.lookAt(0, 2.4, 0)
      const holder = new THREE.Group()
      holder.position.copy(tgt.position)
      tgt.position.set(0, 0, 0)
      holder.lookAt(0, 2.4, 0)
      holder.add(tgt)
      scene.add(holder)
      targets.push({ obj: tgt, speed: 1.2 + i * 0.3 })
    }

    for (let x = -20; x <= 20; x += 5) for (let z = -20; z <= 20; z += 5) staticPts.push(new THREE.Vector3(x, 0, z))
  }

  function setWorld(t: number) {
    for (const d of drones) {
      const a = t * d.speed + d.phase
      d.obj.position.set(d.cx + Math.cos(a) * d.r, d.y + Math.sin(t * 1.7 + d.phase) * 0.4, d.cz + Math.sin(a) * d.r)
      d.obj.rotation.y = t * 2
    }
    for (const tg of targets) tg.obj.rotation.y = t * tg.speed
  }

  function sample(t: number): CamState {
    const h = history
    if (t <= h[0].t) return h[0]
    if (t >= h[h.length - 1].t) return h[h.length - 1]
    let lo = 0
    let hi = h.length - 1
    while (hi - lo > 1) {
      const mid = (lo + hi) >> 1
      if (h[mid].t <= t) lo = mid
      else hi = mid
    }
    const a = h[lo]
    const b = h[hi]
    const f = (t - a.t) / Math.max(1e-9, b.t - a.t)
    return { t, x: a.x + (b.x - a.x) * f, z: a.z + (b.z - a.z) * f, yaw: a.yaw + (b.yaw - a.yaw) * f, pitch: a.pitch + (b.pitch - a.pitch) * f }
  }

  function applyCam(s: CamState) {
    camera.position.set(s.x, 1.7, s.z)
    camera.rotation.order = 'YXZ'
    camera.rotation.set(s.pitch, s.yaw, 0)
  }

  function onKey(down: boolean) {
    return (e: KeyboardEvent) => {
      if (e.target !== e.currentTarget) return
      const k = e.key.toLowerCase()
      if (['w', 'a', 's', 'd', 'arrowup', 'arrowdown', 'arrowleft', 'arrowright', 'q', 'e'].includes(k)) {
        e.preventDefault()
        if (down) keys.add(k)
        else keys.delete(k)
      }
    }
  }

  return {
    mount(canvas) {
      if (!webglAvailable()) return false
      try {
        renderer = new THREE.WebGLRenderer({ canvas, antialias: true })
      } catch {
        return false
      }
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
      camera.updateProjectionMatrix()
    },
    update(t, dt) {
      const userActive = keys.size > 0 || lookDX !== 0 || lookDY !== 0
      if (userActive) lastInput = t
      let yawVel = 0
      let fwd = 0
      let strafe = 0
      if (keys.has('arrowleft') || keys.has('q')) yawVel += 1.8
      if (keys.has('arrowright') || keys.has('e')) yawVel -= 1.8
      if (keys.has('w') || keys.has('arrowup')) fwd += 6
      if (keys.has('s') || keys.has('arrowdown')) fwd -= 6
      if (keys.has('a')) strafe -= 6
      if (keys.has('d')) strafe += 6
      if (t - lastInput > 2.5) {
        // Autopilot: a slow patrol so there is always camera motion.
        yawVel = 0.55 * Math.sin(t * 0.45) + 0.18
        fwd = 3.2
        const dist = Math.hypot(live.x, live.z)
        if (dist > 15) {
          const toCenter = Math.atan2(-live.x, -live.z)
          let diff = toCenter - live.yaw
          diff = Math.atan2(Math.sin(diff), Math.cos(diff))
          yawVel += diff * 1.2
        }
      }
      live.yaw += yawVel * dt - lookDX * 0.004
      live.pitch = Math.max(-0.6, Math.min(0.5, live.pitch - lookDY * 0.003))
      lookDX = 0
      lookDY = 0
      const sy = Math.sin(live.yaw)
      const cy = Math.cos(live.yaw)
      live.x += (-sy * fwd + cy * strafe) * dt
      live.z += (-cy * fwd - sy * strafe) * dt
      const lim = ARENA - 2
      live.x = Math.max(-lim, Math.min(lim, live.x))
      live.z = Math.max(-lim, Math.min(lim, live.z))
      live.t = t
      history.push({ ...live })
      if (history.length > 1200) history = history.slice(-900)
    },
    render(a: RenderArgs) {
      if (!renderer) return
      const split = Math.round(Math.max(0, Math.min(W, a.splitPx)))
      renderer.setViewport(0, 0, W, H)
      if (split > 0) {
        setWorld(a.left.tCam)
        applyCam(sample(a.left.tCam))
        renderer.setScissor(0, 0, split, H)
        renderer.render(scene, camera)
      }
      if (split < W) {
        setWorld(a.right.tCam)
        applyCam(sample(a.right.tCam))
        renderer.setScissor(split, 0, W - split, H)
        renderer.render(scene, camera)
      }
    },
    vectors(tA, tB) {
      const out: Arrow[] = []
      const v = new THREE.Vector3()
      const proj = (p: THREE.Vector3) => {
        v.copy(p).project(camera)
        return { x: ((v.x + 1) / 2) * W, y: ((1 - v.y) / 2) * H, ok: v.z > -1 && v.z < 1 && Math.abs(v.x) < 1.05 && Math.abs(v.y) < 1.05 }
      }
      const sa = sample(tA)
      const sb = sample(tB)
      applyCam(sa)
      camera.updateMatrixWorld()
      const A = staticPts.map(proj)
      applyCam(sb)
      camera.updateMatrixWorld()
      staticPts.forEach((p, i) => {
        const b = proj(p)
        if (A[i].ok && b.ok) out.push({ x: A[i].x, y: A[i].y, dx: clamp(b.x - A[i].x), dy: clamp(b.y - A[i].y) })
      })
      // Drones.
      setWorld(tA)
      applyCam(sa)
      camera.updateMatrixWorld()
      const dA = drones.map((d) => proj(d.obj.position))
      setWorld(tB)
      applyCam(sb)
      camera.updateMatrixWorld()
      drones.forEach((d, i) => {
        const b = proj(d.obj.position)
        if (dA[i].ok && b.ok) out.push({ x: dA[i].x, y: dA[i].y, dx: clamp(b.x - dA[i].x), dy: clamp(b.y - dA[i].y) })
      })
      return out
    },
    bindInput(el) {
      el.tabIndex = 0
      const kd = onKey(true)
      const ku = onKey(false)
      let dragging = false
      let px = 0
      let py = 0
      const pd = (e: PointerEvent) => {
        if ((e.target as HTMLElement).closest('[data-split-handle], button, input, label')) return
        dragging = true
        px = e.clientX
        py = e.clientY
        el.focus({ preventScroll: true })
      }
      const pm = (e: PointerEvent) => {
        if (!dragging) return
        lookDX += e.clientX - px
        lookDY += e.clientY - py
        px = e.clientX
        py = e.clientY
      }
      const pu = () => {
        dragging = false
      }
      const blur = () => keys.clear()
      el.addEventListener('keydown', kd)
      el.addEventListener('keyup', ku)
      el.addEventListener('pointerdown', pd)
      window.addEventListener('pointermove', pm)
      window.addEventListener('pointerup', pu)
      el.addEventListener('blur', blur)
      return () => {
        el.removeEventListener('keydown', kd)
        el.removeEventListener('keyup', ku)
        el.removeEventListener('pointerdown', pd)
        window.removeEventListener('pointermove', pm)
        window.removeEventListener('pointerup', pu)
        el.removeEventListener('blur', blur)
      }
    },
    resetInput() {
      Object.assign(live, { t: 0, x: 0, z: 12, yaw: 0, pitch: -0.04 })
      history = [{ ...live }]
      keys.clear()
      lastInput = -10
    },
    dispose() {
      disposables.forEach((d) => d.dispose())
      renderer?.dispose()
      renderer = null
    },
  }
}

function clamp(d: number) {
  return Math.max(-60, Math.min(60, d))
}
