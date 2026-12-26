import type { NextConfig } from 'next'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'

// The app version lives in the repository root (../VERSION). Read it at build
// time so the site never drifts from the packaged app.
let version = ''
try {
  version = readFileSync(join(__dirname, '..', 'VERSION'), 'utf8').trim()
} catch {
  version = ''
}

const nextConfig: NextConfig = {
  output: 'export',
  images: { unoptimized: true },
  env: { NEXT_PUBLIC_MIDFRAME_VERSION: version },
  turbopack: {
    root: __dirname,
    rules: {
      '*.css': { loaders: ['@tailwindcss/turbopack'] },
    },
  },
}

export default nextConfig
