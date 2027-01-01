const releaseRepo = process.env.NEXT_PUBLIC_RELEASE_REPO?.trim() || ''
const downloadUrl =
  process.env.NEXT_PUBLIC_DOWNLOAD_URL?.trim() ||
  'https://github.com/ruck-syu/midframe/releases/download/v0.0.1/Midframe-0.0.1.dmg'
const repoUrl = releaseRepo
  ? /^https?:\/\//.test(releaseRepo)
    ? releaseRepo
    : `https://github.com/${releaseRepo.replace(/^\/+|\/+$/g, '')}`
  : 'https://github.com/ruck-syu/midframe'

/**
 * Facts about Midframe that the site displays. Every value here must come
 * from the repository (README, VERSION, Packaging/Info.plist) — never invent
 * release URLs, prices, or requirements.
 */
export const site = {
  name: 'Midframe',
  /** From ../VERSION at build time. */
  version: process.env.NEXT_PUBLIC_MIDFRAME_VERSION || null,
  /**
   * Release repository URL. Set NEXT_PUBLIC_RELEASE_REPO (e.g. "owner/repo"
   * or a full URL) when publishing to a public repository.
   */
  repoUrl,
  repoIsPublic: true,
  /**
   * Set NEXT_PUBLIC_DOWNLOAD_URL to a published release asset when one exists.
   * While it is null the Download buttons lead to the build-from-source
   * instructions.
   */
  downloadUrl,
  /** LSMinimumSystemVersion in Packaging/Info.plist. */
  minMacOS: '14.0',
  bundleId: 'dev.midframe.Midframe',
  shortcut: ['⌃', '⌥', 'F'] as const,
}
