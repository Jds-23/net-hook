import { createRootRoute, Link, Outlet, useRouterState } from '@tanstack/react-router'
import { Menu } from 'lucide-react'
import { useEffect, useState } from 'react'
import { AccountFooter } from '@/components/Connect.tsx'
import { Button } from '@/components/ui/button.tsx'
import { Sheet, SheetContent, SheetDescription, SheetTitle } from '@/components/ui/sheet.tsx'
import { sections } from '@/constants.ts'

export const Route = createRootRoute({ component: Root })

function Root() {
  const [open, setOpen] = useState(false)
  const sidebar = <Sidebar />
  const pathname = useRouterState({ select: (s) => s.location.pathname })
  // biome-ignore lint/correctness/useExhaustiveDependencies: close the sheet on navigation
  useEffect(() => setOpen(false), [pathname])

  if (pathname === '/')
    return (
      <div className="h-dvh overflow-y-auto bg-th_base-plane text-th_base md:overflow-hidden">
        <Outlet />
      </div>
    )

  return (
    <div className="grid h-dvh select-none grid-rows-[auto_1fr] overflow-hidden bg-th_base-plane text-th_base md:grid-cols-[240px_1fr] md:grid-rows-1">
      <div className="hidden md:contents">{sidebar}</div>
      <header className="flex items-center justify-between border-th_frame-border border-b-2 bg-th_frame px-4 py-3 md:hidden">
        <Link to="/" className="ir-plaque text-sm">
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

function Sidebar() {
  return (
    <div className="flex h-full flex-col gap-10 overflow-y-auto border-th_frame-border border-r-2 bg-th_frame px-8 py-6 text-sm">
      <Link to="/" className="self-start">
        <h1 className="ir-plaque text-base">net-hook</h1>
      </Link>
      <nav className="flex flex-col gap-6">
        {sections.map(({ title, screens }) => (
          <section className="flex flex-col gap-2" key={title}>
            <h2 className="border-th_separator border-b border-dashed pb-1 font-display font-bold text-th_base text-xs uppercase tracking-[0.08em]">
              {title}
            </h2>
            <ul>
              {screens.map((screen) => (
                <li className="-mx-2" key={screen}>
                  <Link
                    to={`/${screen}`}
                    activeProps={{ className: 'text-th_accent! underline decoration-2 underline-offset-4' }}
                    className="block px-2 py-1 text-th_base-secondary outline-none hover:text-th_base focus-visible:ring-2 focus-visible:ring-th_focus"
                  >
                    {screen}
                  </Link>
                </li>
              ))}
            </ul>
          </section>
        ))}
      </nav>
      <div className="mt-auto border-th_frame-border border-t-2 pt-4">
        <AccountFooter />
      </div>
    </div>
  )
}
