import { Moon, Sun } from 'lucide-react'
import type { ColorScheme } from '@/lib/theme.ts'
import { cn } from '@/lib/utils.ts'

/** Port of Porto's ThemeSwitch: a pill with sun and moon, the active one in base color. */
export function ThemeSwitch({ value, onChange }: { value: ColorScheme; onChange: (v: ColorScheme) => void }) {
  const dark = value === 'dark'
  return (
    <button
      type="button"
      role="switch"
      aria-checked={dark}
      aria-label="Dark mode"
      title={dark ? 'Switch to light mode' : 'Switch to dark mode'}
      onClick={() => onChange(dark ? 'light' : 'dark')}
      onKeyDown={(e) => {
        if (e.key === 'ArrowLeft') onChange('light')
        if (e.key === 'ArrowRight') onChange('dark')
      }}
      className="inline-flex h-[26px] w-[50px] items-center justify-center gap-2 rounded-[13px] border border-th_field-border outline-none focus-visible:ring-2 focus-visible:ring-th_focus"
    >
      <Sun className={cn('size-3.5', dark ? 'text-th_base-secondary' : 'text-th_base')} />
      <Moon className={cn('size-3.5', dark ? 'text-th_base' : 'text-th_base-secondary')} />
    </button>
  )
}
