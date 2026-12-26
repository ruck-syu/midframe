/**
 * Facts about Midframe that the site displays. Every value here must come
 * from the repository (README, VERSION, Packaging/Info.plist) — never invent
 * release URLs, prices, or requirements.
 */
export const site = {
  name: 'Midframe',
  /** From ../VERSION at build time. */
  version: process.env.NEXT_PUBLIC_MIDFRAME_VERSION || null,
  /** git remote origin. The repository is currently private. */
  repoUrl: 'https://github.com/ruck-syu/midframe',
  repoIsPublic: false,
  /**
   * Set this to a published release asset when one exists. While it is null
   * the Download buttons lead to the build-from-source instructions.
   */
  downloadUrl: null as string | null,
  /** LSMinimumSystemVersion in Packaging/Info.plist. */
  minMacOS: '14.0',
  bundleId: 'dev.midframe.Midframe',
  shortcut: ['⌃', '⌥', 'F'] as const,
}
