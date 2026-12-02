import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { createRouter, RouterProvider } from '@tanstack/react-router'
import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import { WagmiProvider } from 'wagmi'
import { TooltipProvider } from '@/components/ui/tooltip.tsx'
import { AccountProvider, CuratorProvider } from '@/lib/account.tsx'
import { config } from '@/lib/wagmi.ts'
import { routeTree } from './routeTree.gen.ts'
import './index.css'

const queryClient = new QueryClient()
const router = createRouter({ routeTree })

declare module '@tanstack/react-router' {
  interface Register {
    router: typeof router
  }
}

// biome-ignore lint/style/noNonNullAssertion: index.html has #root
createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <WagmiProvider config={config}>
      <QueryClientProvider client={queryClient}>
        <AccountProvider>
          <CuratorProvider>
            <TooltipProvider delayDuration={200}>
              <RouterProvider router={router} />
            </TooltipProvider>
          </CuratorProvider>
        </AccountProvider>
      </QueryClientProvider>
    </WagmiProvider>
  </StrictMode>,
)
