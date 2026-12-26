let cached: boolean | null = null

/** Probe WebGL on a throwaway canvas so the real canvas stays free for a 2D fallback. */
export function webglAvailable(): boolean {
  if (cached !== null) return cached
  try {
    const c = document.createElement('canvas')
    const gl = (c.getContext('webgl2') || c.getContext('webgl')) as WebGLRenderingContext | null
    cached = !!gl
    gl?.getExtension('WEBGL_lose_context')?.loseContext()
  } catch {
    cached = false
  }
  return cached
}
