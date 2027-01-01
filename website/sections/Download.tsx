'use client'
import { motion } from 'motion/react'
import { LogoMark, Wordmark } from '@/components/Logo'
import { useReducedMotion } from '@/lib/hooks'
import { site } from '@/lib/site'

export function Download() {
  const reduced = useReducedMotion()
  return (
    <section id="download" aria-labelledby="download-title" className="mt-20 bg-surface-2">
      <div className="shell flex flex-col items-center py-16 text-center md:py-24">
        <motion.div
          initial={false}
          whileInView={reduced ? undefined : { rotate: [0, -10, 8, 0], scale: [1, 1.15, 1] }}
          viewport={{ once: true, amount: 1 }}
          transition={{ duration: 0.55 }}
        >
          <LogoMark size={68} />
        </motion.div>
        <h2 id="download-title" className="mt-5">
          Get Midframe.
        </h2>
        <p className="lead">
          {site.downloadUrl ? (
            'Download Midframe for your Apple Silicon Mac.'
          ) : (
            <>
              Midframe is a prototype. There’s no packaged download yet.{' '}
              {site.repoIsPublic
                ? 'You can build it from source.'
                : 'You’ll need access to the private GitHub repository to build it.'}
            </>
          )}
        </p>
        <div className="mt-7 flex flex-wrap justify-center gap-3">
          <a className="cta" href={site.downloadUrl ?? '#build'}>
            {site.downloadUrl ? 'Download Midframe' : 'Build from source'}
          </a>
          <a
            className="rounded-full border border-line-strong px-5 py-3 font-semibold hover:border-fg"
            href={site.repoUrl}
            rel="noopener"
          >
            GitHub{!site.repoIsPublic && ' (private)'}
          </a>
        </div>
        <p className="mt-5 text-sm text-muted">
          {site.version && `Version ${site.version} · `}Apple Silicon · macOS {site.minMacOS} or later
        </p>
      </div>

      <div className="shell grid gap-8 pb-16 lg:grid-cols-2 lg:gap-16">
        <div id="build" className="min-w-0">
          <h3 className="text-2xl font-bold tracking-tight">Build from source</h3>
          <p className="mt-3 text-muted">
            Run these commands in the project folder. You only need the first one once to keep your permissions across builds.
          </p>
          <pre className="mt-4 rounded-2xl bg-ink p-4 font-mono text-[clamp(.7rem,2.6vw,.87rem)] leading-loose whitespace-pre-wrap [overflow-wrap:anywhere]">
            <code>{`./scripts/setup-local-signing.sh
./scripts/build-app.sh
open build/Midframe.app`}</code>
          </pre>
        </div>
        <div>
          <h3 className="text-2xl font-bold tracking-tight">Your first session</h3>
          <ol className="mt-4 flex list-decimal flex-col gap-3 pl-6 text-muted marker:font-bold marker:text-accent">
            <li>Open Midframe from the menu bar.</li>
            <li>Allow Screen Recording when macOS asks.</li>
            <li>Choose an app or display and a content mode. Press Start or use Control + Option + F.</li>
          </ol>
          <details className="disclosure mt-5">
            <summary className="font-semibold">Having trouble with permissions?</summary>
            <p className="mt-3 leading-relaxed text-muted">
              In System Settings, go to Privacy &amp; Security, then Screen &amp; System Audio Recording. Enable Midframe and reopen
              it. If macOS keeps asking after a rebuild, reset the old permission with{' '}
              <code className="text-sm text-fg [overflow-wrap:anywhere]">tccutil reset ScreenCapture {site.bundleId}</code>. Build with
              the local signing identity and grant permission again.
            </p>
          </details>
        </div>
      </div>

      <footer className="bg-ink">
        <div className="shell flex flex-col gap-6 py-9">
          <div className="flex flex-col gap-5 md:flex-row md:items-center md:justify-between">
            <a href="#top" aria-label="Midframe home">
              <Wordmark />
            </a>
            <p className="max-w-xl text-sm leading-relaxed text-muted">
              These browser demos show ideal in-between frames. They don’t run Midframe’s engine or simulate its delay. Measurements come
              from the project README.
            </p>
            <a href="#top" className="shrink-0 font-semibold">
              Back to top ↑
            </a>
          </div>
          <div className="flex flex-col gap-3 border-t border-line pt-6 text-sm text-muted md:flex-row md:items-center md:justify-between">
            <p>© 2026 Midframe</p>
            <p className="max-w-xl leading-relaxed md:text-center">
              All frame generation runs locally on your Mac with no telemetry. Optional update checks fetch release metadata from GitHub only.
            </p>
            <div className="flex flex-wrap items-center gap-4 shrink-0">
              {site.downloadUrl && (
                <a href={`${site.repoUrl}/releases`} rel="noopener" className="hover:text-fg">
                  Releases
                </a>
              )}
              <a href={site.repoUrl} rel="noopener" className="hover:text-fg">
                GitHub{!site.repoIsPublic && ' (private)'}
              </a>
            </div>
          </div>
        </div>
      </footer>
    </section>
  )
}
