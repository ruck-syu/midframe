'use client'
import { useEffect, useState } from 'react'
import { Wordmark } from '@/components/Logo'
import { site } from '@/lib/site'

function readIsDark() {
  return getComputedStyle(document.documentElement).colorScheme === 'dark'
}

export function Nav() {
  const [dark, setDark] = useState(false)
  const [menuOpen, setMenuOpen] = useState(false)

  useEffect(() => {
    setDark(readIsDark())
    const media = window.matchMedia('(prefers-color-scheme: dark)')
    const sync = () => {
      if (!document.documentElement.dataset.theme) setDark(media.matches)
    }
    media.addEventListener('change', sync)
    return () => media.removeEventListener('change', sync)
  }, [])

  const toggleTheme = () => {
    const root = document.documentElement
    const next = !readIsDark()
    root.dataset.theme = next ? 'dark' : 'light'
    setDark(next)
    try {
      localStorage.setItem('midframe-theme', root.dataset.theme)
    } catch {
      // A theme switch still works for this visit if storage is disabled.
    }
  }

  return (
    <header id="top">
      <nav aria-label="Primary" className="shell masthead">
        <a href="#top" aria-label="Midframe home">
          <Wordmark />
        </a>
        <div className="nav-links">
          <a href="#experience">Demos</a>
          <a href="#preview">App preview</a>
          <a href="#faq">FAQ</a>
        </div>
        <div className="flex items-center gap-1 sm:gap-5">
          <button
            type="button"
            aria-label={dark ? 'Switch to light theme' : 'Switch to dark theme'}
            aria-pressed={dark}
            title={dark ? 'Switch to light theme' : 'Switch to dark theme'}
            onClick={toggleTheme}
            className="theme-button"
          >
            <svg
              width="21"
              height="21"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="2"
              strokeLinecap="round"
              strokeLinejoin="round"
              aria-hidden
            >
              <path className="moon" d="M20.8 14A9 9 0 0110 3.2 9 9 0 1020.8 14Z" />
              <g className="sun">
                <circle cx="12" cy="12" r="4" />
                <path d="M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.4 1.4m11.2 11.2L19 19m0-14-1.4 1.4M6.4 17.6 5 19" />
              </g>
            </svg>
          </button>
          <a href={site.downloadUrl ?? '#download'} className="cta">
            <svg aria-hidden width="17" height="20" viewBox="0 0 20 23" fill="currentColor">
              <path d="M14.4 0c.2 2.7-2.1 5.2-4.6 5.1C9.6 2.7 11.8.3 14.4 0ZM19 16.6c-.4 1.3-2.3 5.6-4.6 5.6-1.3 0-2-.8-3.9-.8-1.8 0-2.6.8-3.8.8C4 22.2.9 16.6.9 12.1c0-4 2.5-6.5 5.6-6.5 1.6 0 3 1 4 1s2.8-1.1 4.5-1.1c1.8 0 3.4.8 4.4 2.3-3.8 2.4-3.5 7 .6 8.5Z" />
            </svg>
            {site.downloadUrl ? 'Download' : 'Get Midframe'}
          </a>
          <button
            type="button"
            className="menu-toggle"
            aria-label={menuOpen ? 'Close navigation menu' : 'Open navigation menu'}
            aria-expanded={menuOpen}
            aria-controls="mobile-nav"
            onClick={() => setMenuOpen((o) => !o)}
          >
            <svg width="21" height="21" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" aria-hidden>
              {menuOpen ? (
                <path d="M6 6l12 12M18 6L6 18" />
              ) : (
                <path d="M4 7h16M4 12h16M4 17h16" />
              )}
            </svg>
          </button>
        </div>
      </nav>
      <div id="mobile-nav" className="shell mobile-nav" hidden={!menuOpen}>
        <a href="#experience" onClick={() => setMenuOpen(false)}>Demos</a>
        <a href="#preview" onClick={() => setMenuOpen(false)}>App preview</a>
        <a href="#faq" onClick={() => setMenuOpen(false)}>FAQ</a>
      </div>
    </header>
  )
}
