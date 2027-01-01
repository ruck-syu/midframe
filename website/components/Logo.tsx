import { useId } from 'react'

/** Three frames matching the Midframe app icon: violet source frames with a mint generated midpoint. */
export function LogoMark({ size = 32, className = '' }: { size?: number; className?: string }) {
  const id = useId().replace(/:/g, '')
  const violetFaceId = `${id}-vf`
  const mintFaceId = `${id}-mf`
  const cardClipId = `${id}-cc`

  return (
    <svg width={size * 1.2} height={size} viewBox="118 182 788 660" aria-hidden className={className}>
      <defs>
        <linearGradient id={violetFaceId} x1="-60" y1="-188" x2="24" y2="188" gradientUnits="userSpaceOnUse">
          <stop offset="0%" stopColor="#b497ff" />
          <stop offset="100%" stopColor="#8a5cf0" />
        </linearGradient>
        <linearGradient id={mintFaceId} x1="-60" y1="-188" x2="24" y2="188" gradientUnits="userSpaceOnUse">
          <stop offset="0%" stopColor="#c6ffe0" />
          <stop offset="100%" stopColor="#58f8bf" />
        </linearGradient>
        <clipPath id={cardClipId}>
          <rect x="-155" y="-188" width="310" height="376" rx="74" />
        </clipPath>
      </defs>

      {/* Back-left violet source frame */}
      <g transform="translate(352 596) matrix(1 0 -0.21 1 0 0)">
        <rect x="-174" y="-207" width="348" height="414" rx="93" fill="#2a1c42" />
        <rect x="-155" y="-171" width="310" height="376" rx="74" fill="#5428b8" />
        <g clipPath={`url(#${cardClipId})`}>
          <rect x="-155" y="-188" width="310" height="376" rx="74" fill={`url(#${violetFaceId})`} />
        </g>
        <path
          d="M -130 -126 Q -122 -163 -81 -165"
          fill="none"
          stroke="#d9c8ff"
          strokeOpacity="0.92"
          strokeWidth="14"
          strokeLinecap="round"
        />
        <circle cx="-49.5" cy="-164.5" r="7.5" fill="#d9c8ff" fillOpacity="0.85" />
      </g>

      {/* Back-right violet source frame */}
      <g transform="translate(672 404) matrix(1 0 -0.21 1 0 0)">
        <rect x="-174" y="-207" width="348" height="414" rx="93" fill="#2a1c42" />
        <rect x="-155" y="-171" width="310" height="376" rx="74" fill="#5428b8" />
        <g clipPath={`url(#${cardClipId})`}>
          <rect x="-155" y="-188" width="310" height="376" rx="74" fill={`url(#${violetFaceId})`} />
        </g>
        <path
          d="M -130 -126 Q -122 -163 -81 -165"
          fill="none"
          stroke="#d9c8ff"
          strokeOpacity="0.92"
          strokeWidth="14"
          strokeLinecap="round"
        />
        <circle cx="-49.5" cy="-164.5" r="7.5" fill="#d9c8ff" fillOpacity="0.85" />
      </g>

      {/* Center mint generated frame */}
      <g transform="translate(512 500) matrix(1 0 -0.21 1 0 0)">
        <rect x="-174" y="-207" width="348" height="414" rx="93" fill="#2a1c42" />
        <rect x="-155" y="-171" width="310" height="376" rx="74" fill="#14b2a0" />
        <g clipPath={`url(#${cardClipId})`}>
          <rect x="-155" y="-188" width="310" height="376" rx="74" fill={`url(#${mintFaceId})`} />
        </g>
        <path
          d="M -130 -126 Q -122 -163 -81 -165"
          fill="none"
          stroke="#e4fff0"
          strokeOpacity="0.92"
          strokeWidth="14"
          strokeLinecap="round"
        />
        <circle cx="-49.5" cy="-164.5" r="7.5" fill="#e4fff0" fillOpacity="0.85" />
        <rect x="-76" y="-55" width="56" height="128" rx="28" fill="#e4fff0" fillOpacity="0.7" />
        <rect x="-76" y="-60" width="56" height="128" rx="28" fill="#2a1c42" />
        <rect x="-62" y="-45" width="17" height="26" rx="8.5" fill="#e4fff0" fillOpacity="0.94" />
        <rect x="38" y="-55" width="56" height="128" rx="28" fill="#e4fff0" fillOpacity="0.7" />
        <rect x="38" y="-60" width="56" height="128" rx="28" fill="#2a1c42" />
        <rect x="52" y="-45" width="17" height="26" rx="8.5" fill="#e4fff0" fillOpacity="0.94" />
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
