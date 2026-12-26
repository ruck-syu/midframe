'use client'
import { useId } from 'react'

export function Segmented<T extends string | number>({
  label,
  value,
  options,
  onChange,
  accent = false,
  hideLabel = false,
  size = 'md',
}: {
  label: string
  value: T
  options: readonly { value: T; label: string; disabled?: boolean }[]
  onChange: (v: T) => void
  accent?: boolean
  hideLabel?: boolean
  size?: 'sm' | 'md'
}) {
  const name = useId()
  return (
    <fieldset className="flex flex-col gap-1.5 min-w-0 border-0 p-0 m-0">
      <legend className={hideLabel ? 'sr-only' : 'mb-1.5 font-mono text-[10px] uppercase tracking-[0.14em] text-muted'}>
        {label}
      </legend>
      <div className={`seg ${accent ? 'seg-accent' : ''} ${size === 'sm' ? 'text-xs' : ''}`}>
        {options.map((o) => (
          <label key={String(o.value)} style={size === 'sm' ? { minHeight: '1.75rem', minWidth: '2.25rem', padding: '0 0.55rem' } : undefined}>
            <input
              type="radio"
              name={name}
              value={String(o.value)}
              checked={o.value === value}
              disabled={o.disabled}
              onChange={() => onChange(o.value)}
            />
            {o.label}
          </label>
        ))}
      </div>
    </fieldset>
  )
}

export function Switch({
  label,
  checked,
  onChange,
  disabled,
  hint,
}: {
  label: string
  checked: boolean
  onChange: (v: boolean) => void
  disabled?: boolean
  hint?: string
}) {
  const id = useId()
  return (
    <div className="flex items-center justify-between gap-4">
      <label htmlFor={id} className={`text-[13px] ${disabled ? 'text-dim' : 'text-fg'}`}>
        {label}
        {hint && <span className="block text-[11px] text-muted">{hint}</span>}
      </label>
      <input
        id={id}
        type="checkbox"
        role="switch"
        className="switch"
        checked={checked}
        disabled={disabled}
        onChange={(e) => onChange(e.target.checked)}
      />
    </div>
  )
}

export function Range({
  label,
  value,
  min,
  max,
  step,
  onChange,
  format,
  hideLabel,
}: {
  label: string
  value: number
  min: number
  max: number
  step: number
  onChange: (v: number) => void
  format?: (v: number) => string
  hideLabel?: boolean
}) {
  const id = useId()
  const pct = ((value - min) / (max - min)) * 100
  const text = format ? format(value) : String(value)
  return (
    <div className="flex flex-col gap-0.5 min-w-0">
      <div className={hideLabel ? 'sr-only' : 'flex items-baseline justify-between gap-3'}>
        <label htmlFor={id} className="font-mono text-[10px] uppercase tracking-[0.14em] text-muted">
          {label}
        </label>
        <output htmlFor={id} className="font-mono text-[11px] text-fg tnum">
          {text}
        </output>
      </div>
      <input
        id={id}
        type="range"
        className="range"
        min={min}
        max={max}
        step={step}
        value={value}
        aria-valuetext={text}
        style={{ ['--p' as string]: `${pct}%` }}
        onChange={(e) => onChange(Number(e.target.value))}
      />
    </div>
  )
}

export function Eyebrow({ children }: { children: React.ReactNode }) {
  return <p className="font-mono text-[11px] uppercase tracking-[0.18em] text-muted">{children}</p>
}

export function SectionHead({
  eyebrow,
  title,
  body,
  id,
  align = 'left',
}: {
  eyebrow: string
  title: React.ReactNode
  body?: React.ReactNode
  id?: string
  align?: 'left' | 'center'
}) {
  return (
    <div className={`flex flex-col gap-4 ${align === 'center' ? 'items-center text-center' : ''}`}>
      <Eyebrow>{eyebrow}</Eyebrow>
      <h2 id={id} className="text-[clamp(2rem,5vw,3.75rem)] font-semibold leading-[1.02] tracking-[-0.035em] text-balance">
        {title}
      </h2>
      {body && <p className="max-w-xl text-[17px] leading-relaxed text-muted text-pretty">{body}</p>}
    </div>
  )
}

/** Small tag marking a value or view as simulated rather than measured. */
export function SimTag({ children = 'Simulated' }: { children?: React.ReactNode }) {
  return (
    <span className="inline-flex items-center gap-1.5 rounded-[4px] border border-line px-1.5 py-0.5 font-mono text-[10px] uppercase tracking-[0.12em] text-muted">
      <span aria-hidden className="size-1 rounded-full bg-muted" />
      {children}
    </span>
  )
}

export function ButtonLink({
  href,
  children,
  variant = 'primary',
  ...rest
}: { href: string; children: React.ReactNode; variant?: 'primary' | 'ghost' } & React.AnchorHTMLAttributes<HTMLAnchorElement>) {
  const base =
    'inline-flex items-center justify-center gap-2 rounded-full px-5 h-11 text-[15px] font-medium transition-colors'
  const styles =
    variant === 'primary'
      ? 'bg-fg text-ink hover:bg-white'
      : 'border border-line-strong text-fg hover:border-muted'
  return (
    <a href={href} className={`${base} ${styles}`} {...rest}>
      {children}
    </a>
  )
}
