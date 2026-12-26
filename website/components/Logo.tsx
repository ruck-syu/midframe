/** Three frames traveling along a motion path. */
export function LogoMark({ size = 32, className = '' }: { size?: number; className?: string }) {
  return (
    <svg width={size * 1.25} height={size} viewBox="0 0 40 32" aria-hidden className={className}>
      <g transform="skewX(-15) translate(8 0)">
        <rect y="10" width="15" height="21" rx="5" fill="#ffba39" />
        <rect x="8" y="5" width="15" height="22" rx="5" fill="#ff654e" />
        <rect x="16" width="15" height="23" rx="5" fill="#7953ff" />
      </g>
    </svg>
  )
}

export function Wordmark() {
  return (
    <span className="wordmark">
      <LogoMark />
      Midframe
    </span>
  )
}
