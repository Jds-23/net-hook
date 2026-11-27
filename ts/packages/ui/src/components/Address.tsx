import { ExternalLink } from 'lucide-react'
import type { Address as Addr } from 'viem'
import { shortAddr } from '@/lib/format.ts'
import { explorer } from '@/lib/wagmi.ts'
import { CopyButton } from './Details.tsx'

export function Address({
  value,
  kind = 'address',
}: {
  value: Addr | string
  kind?: 'address' | 'tx' | 'none'
}) {
  return (
    <span className="flex items-center gap-1 font-mono">
      <span title={value} className="whitespace-nowrap">
        {shortAddr(value)}
      </span>
      <CopyButton text={value} />
      {kind !== 'none' && (
        <a
          href={`${explorer}/${kind}/${value}`}
          target="_blank"
          rel="noreferrer"
          aria-label="Open in explorer"
          className="rounded-th_small p-1 text-th_base-secondary hover:text-th_accent"
        >
          <ExternalLink className="size-3.5" />
        </a>
      )}
    </span>
  )
}
