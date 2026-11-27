import { createRootRoute, Link, Outlet, useRouterState } from '@tanstack/react-router'
import { Menu } from 'lucide-react'
import { useEffect, useState } from 'react'
import { ConnectButton } from '@/components/Connect.tsx'
import { ThemeSwitch } from '@/components/ThemeSwitch.tsx'
import { Button } from '@/components/ui/button.tsx'
import { Sheet, SheetContent, SheetDescription, SheetTitle } from '@/components/ui/sheet.tsx'
import { sections } from '@/constants.ts'
import { type ColorScheme, useColorScheme } from '@/lib/theme.ts'

export const Route = createRootRoute({ component: Root })

function Root() {
  const [open, setOpen] = useState(false)
  const [scheme, setScheme] = useColorScheme()
  const sidebar = <Sidebar scheme={scheme} setScheme={setScheme} />
  const pathname = useRouterState({ select: (s) => s.location.pathname })
  // biome-ignore lint/correctness/useExhaustiveDependencies: close the sheet on navigation
  useEffect(() => setOpen(false), [pathname])

  return (
    <div className="grid h-dvh select-none grid-rows-[auto_1fr] overflow-hidden bg-th_base-plane text-th_base md:grid-cols-[220px_1fr] md:grid-rows-1">
      <div className="hidden md:contents">{sidebar}</div>
      <header className="flex items-center justify-between border-th_frame-border border-b bg-th_frame px-4 py-3 md:hidden">
        <Link to="/" className="font-medium text-sm">
          net-hook
        </Link>
        <Button variant="ghost" size="icon-sm" aria-label="Open menu" onClick={() => setOpen(true)}>
          <Menu />
        </Button>
      </header>
      <Sheet open={open} onOpenChange={setOpen}>
        <SheetContent
          side="left"
          showCloseButton={false}
          className="w-[260px] gap-0 border-th_frame-border bg-th_frame p-0"
        >
          <SheetTitle className="sr-only">Navigation</SheetTitle>
          <SheetDescription className="sr-only">Screens</SheetDescription>
          {sidebar}
        </SheetContent>
      </Sheet>
      <main className="min-w-0 overflow-y-auto px-4 py-6 md:px-16 md:py-12">
        <Outlet />
      </main>
    </div>
  )
}

function Sidebar({ scheme, setScheme }: { scheme: ColorScheme; setScheme: (v: ColorScheme) => void }) {
  return (
    <div className="flex h-full flex-col gap-12 overflow-y-auto border-th_frame-border border-r bg-th_frame px-8 py-6 text-sm">
      <div className="flex items-center justify-between">
        <Link to="/">
          <h1>net-hook</h1>
        </Link>
        <ThemeSwitch value={scheme} onChange={setScheme} />
      </div>
      <nav className="flex flex-col gap-4">
        {sections.map(({ title, screens }) => (
          <section className="flex flex-col gap-2" key={title}>
            <h1 className="text-th_base">{title}</h1>
            <ul>
              {screens.map((screen) => (
                <li className="-mx-2" key={screen}>
                  <Link
                    to={`/${screen}`}
                    activeProps={{ className: 'text-th_accent!' }}
                    className="block rounded-[2px] px-2 py-1 text-th_base-secondary outline-none hover:text-th_base focus-visible:ring-2 focus-visible:ring-th_focus"
                  >
                    {screen}
                  </Link>
                </li>
              ))}
            </ul>
          </section>
        ))}
      </nav>
      <div className="mt-auto">
        <ConnectButton />
      </div>
    </div>
  )
}
