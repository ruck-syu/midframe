/** Times at which one side of a comparison samples the scene. */
export interface ViewTime {
  /** Time for camera / global motion — what interpolation smooths. */
  tCam: number
  /** Time for held content such as hand-drawn poses or film grain: always a real source frame. */
  tContent: number
  /** Raw clock time (used by the "naive blend" teaching aid). */
  tRaw: number
  generated: boolean
}

export interface RenderArgs {
  left: ViewTime
  right: ViewTime
  /** Divider position in CSS px from the left edge. */
  splitPx: number
  /** Canvas size in CSS px. */
  w: number
  h: number
  dpr: number
  srcFps: number
}

/** A motion vector in CSS px. */
export interface Arrow {
  x: number
  y: number
  dx: number
  dy: number
}

export interface DemoScene {
  /** Returns false if the scene can't run here (e.g. no WebGL). */
  mount(canvas: HTMLCanvasElement): boolean
  resize(w: number, h: number, dpr: number): void
  /** Integrate interactive input; called once per tick with simulation time. */
  update?(t: number, dt: number): void
  render(args: RenderArgs): void
  /** Screen-space motion between two instants, for the motion-vector overlay. */
  vectors?(tA: number, tB: number, w: number, h: number): Arrow[]
  setOption?(key: string, value: unknown): void
  /** Attach keyboard/pointer input. Returns a cleanup function. */
  bindInput?(el: HTMLElement): () => void
  /** Forget input history (after reset / scrubbing). */
  resetInput?(): void
  dispose(): void
}

export type SceneFactory = () => Promise<DemoScene>
