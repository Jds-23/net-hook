import { getDeployment, netActions } from '@net-hook/sdk'
import { useQuery, useQueryClient } from '@tanstack/react-query'
import { useEffect, useMemo, useState } from 'react'
import { type Address, erc20Abi, parseUnits, zeroAddress } from 'viem'
import { usePublicClient, useReadContracts } from 'wagmi'
import { useAccount } from './account.tsx'
import { chain } from './wagmi.ts'

export const deployment = getDeployment(chain.id)

export const REFETCH_MS = 10_000

export function usePublicNet() {
  const client = usePublicClient({ chainId: chain.id })
  return useMemo(() => client.extend(netActions()), [client])
}

/** Read hook for Net data: polled, keyed under `net` so writes can invalidate everything. */
export function useNetQuery<T>(key: readonly unknown[], fn: () => Promise<T>, enabled = true) {
  return useQuery({ queryKey: ['net', ...key], queryFn: fn, refetchInterval: REFETCH_MS, enabled })
}

export function useInvalidateNet() {
  const qc = useQueryClient()
  return () => qc.invalidateQueries()
}

export const tokenAddrs = [deployment.token0, deployment.token1] as const

export function useTokenSymbols() {
  const { data } = useReadContracts({
    contracts: tokenAddrs.map((address) => ({ address, abi: erc20Abi, functionName: 'symbol' }) as const),
    query: { staleTime: Number.POSITIVE_INFINITY },
  })
  return [data?.[0]?.result ?? 'token0', data?.[1]?.result ?? 'token1'] as const
}

export function useTokenBalances() {
  const { address } = useAccount()
  return useReadContracts({
    contracts: tokenAddrs.map(
      (token) =>
        ({
          address: token,
          abi: erc20Abi,
          functionName: 'balanceOf',
          args: [address ?? zeroAddress],
        }) as const,
    ),
    query: { enabled: !!address, refetchInterval: REFETCH_MS, select: (r) => r.map((x) => x.result) },
  })
}

export function useDebounced<T>(value: T, ms = 300) {
  const [v, setV] = useState(value)
  useEffect(() => {
    const t = setTimeout(() => setV(value), ms)
    return () => clearTimeout(t)
  }, [value, ms])
  return v
}

/** Parse an 18-decimal amount; undefined when empty or malformed. */
export function parseAmount(s: string) {
  if (!/^\d*\.?\d*$/.test(s) || s === '' || s === '.') return undefined
  try {
    return parseUnits(s, 18)
  } catch {
    return undefined
  }
}

/** The account's allowances of both tokens to `spender`. */
export function useAllowances(spender: Address) {
  const { address } = useAccount()
  return useReadContracts({
    contracts: tokenAddrs.map(
      (token) =>
        ({
          address: token,
          abi: erc20Abi,
          functionName: 'allowance',
          args: [address ?? zeroAddress, spender],
        }) as const,
    ),
    query: { enabled: !!address, refetchInterval: REFETCH_MS, select: (r) => r.map((x) => x.result) },
  })
}
