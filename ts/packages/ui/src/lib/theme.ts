import { useEffect, useState } from 'react'

export type ColorScheme = 'light' | 'dark'

const KEY = 'net-hook:color-scheme'

function initial(): ColorScheme {
  try {
    const v = localStorage.getItem(KEY)
    if (v === 'light' || v === 'dark') return v
  } catch {}
  return window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light'
}

export function useColorScheme() {
  const [scheme, setScheme] = useState<ColorScheme>(initial)
  useEffect(() => {
    document.documentElement.classList.toggle('dark', scheme === 'dark')
    try {
      localStorage.setItem(KEY, scheme)
    } catch {}
  }, [scheme])
  return [scheme, setScheme] as const
}
