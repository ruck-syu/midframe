import { ContentModes } from './ContentModes'

export function Hero() {
  return (
    <section className="shell" aria-labelledby="hero-title">
      <div className="intro">
        <h1 id="hero-title">
          Smoother motion on Mac.
          <svg aria-hidden viewBox="0 0 64 64" fill="none" strokeLinecap="round" strokeWidth="8">
            <path stroke="#ff7051" d="M8 26Q10 16 16 5" />
            <path stroke="#ffb72e" d="M27 35Q39 23 51 19" />
            <path stroke="#9269ff" d="M36 54Q49 52 58 54" />
          </svg>
        </h1>
        <p>Midframe adds frames in real time for smoother anime, movies and games on Apple Silicon Macs.</p>
      </div>
      <ContentModes />
    </section>
  )
}
