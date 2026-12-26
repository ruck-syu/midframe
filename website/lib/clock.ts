/** A shared, pausable, scrubbable simulation clock (seconds). */
export class SimClock {
  t = 0
  speed = 1
  playing = true
  private last = -1

  tick(nowMs: number): number {
    if (this.last < 0) this.last = nowMs
    const dt = Math.min(0.1, (nowMs - this.last) / 1000)
    this.last = nowMs
    if (this.playing) this.t += dt * this.speed
    return this.playing ? dt * this.speed : 0
  }

  /** Forget the last timestamp so a resumed loop doesn't jump. */
  resync() {
    this.last = -1
  }

  set(t: number) {
    this.t = Math.max(0, t)
  }

  reset() {
    this.t = 0
    this.last = -1
  }
}
