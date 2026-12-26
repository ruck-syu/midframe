import { Download } from '@/sections/Download'
import { Hero } from '@/sections/Hero'
import { Limitations } from '@/sections/Limitations'
import { Nav } from '@/sections/Nav'
import { ProductPreview } from '@/sections/ProductPreview'
import { UnderTheHood } from '@/sections/UnderTheHood'

export default function Page() {
  return (
    <>
      <a
        href="#main"
        className="sr-only focus:not-sr-only focus:fixed focus:left-4 focus:top-4 focus:z-[60] focus:rounded focus:bg-fg focus:px-3 focus:py-2 focus:text-ink"
      >
        Skip to content
      </a>
      <Nav />
      <main id="main">
        <Hero />
        <ProductPreview />
        <Limitations />
        <UnderTheHood />
        <Download />
      </main>
    </>
  )
}
