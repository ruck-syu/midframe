import type { Metadata, Viewport } from 'next'
import localFont from 'next/font/local'
import './globals.css'

const display = localFont({
  src: '../node_modules/@fontsource-variable/pixelify-sans/files/pixelify-sans-latin-wght-normal.woff2',
  weight: '400 700',
  variable: '--font-display',
})
const sans = localFont({
  src: '../node_modules/@fontsource-variable/plus-jakarta-sans/files/plus-jakarta-sans-latin-wght-normal.woff2',
  weight: '200 800',
  variable: '--font-body',
})

export const metadata: Metadata = {
  title: 'Midframe — Smoother motion on Mac',
  description:
    'See how Midframe fills the gaps between frames in games, anime and movies on Apple Silicon Macs. Try the interactive comparisons and app preview.',
}

export const viewport: Viewport = { colorScheme: 'light dark' }

export default function RootLayout({ children }: { children: React.ReactNode }) {
  return (
    <html lang="en" className={`${display.variable} ${sans.variable}`} suppressHydrationWarning>
      <head>
        <script
          dangerouslySetInnerHTML={{
            __html: `try {
          const theme = localStorage.getItem('midframe-theme');
          if (theme === 'dark' || theme === 'light') document.documentElement.dataset.theme = theme;
        } catch {}`,
          }}
        />
      </head>
      <body>{children}</body>
    </html>
  )
}
