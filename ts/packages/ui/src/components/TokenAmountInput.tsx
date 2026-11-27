import { useId } from 'react'
import { Input } from '@/components/ui/input.tsx'
import { Label } from '@/components/ui/label.tsx'
import { tokens } from '@/lib/format.ts'

export function TokenAmountInput({
  label,
  value,
  onChange,
  balance,
  balanceLabel = 'Balance',
  disabled,
}: {
  label: string
  value: string
  onChange: (v: string) => void
  balance?: bigint
  balanceLabel?: string
  disabled?: boolean
}) {
  const id = useId()
  return (
    <div className="flex flex-col gap-1.5">
      <div className="flex items-baseline justify-between text-sm">
        <Label htmlFor={id}>{label}</Label>
        {balance !== undefined && (
          <span className="text-th_base-secondary">
            {balanceLabel} <span className="font-mono tabular-nums">{tokens(balance)}</span>
            <button
              type="button"
              disabled={disabled}
              className="ml-2 text-th_accent hover:underline disabled:opacity-50"
              onClick={() => onChange(tokens(balance, 18))}
            >
              Max
            </button>
          </span>
        )}
      </div>
      <Input
        id={id}
        inputMode="decimal"
        placeholder="0.0"
        autoComplete="off"
        className="h-10 bg-th_field font-mono tabular-nums"
        value={value}
        disabled={disabled}
        onChange={(e) => onChange(e.target.value.replace(/[^0-9.]/g, ''))}
      />
    </div>
  )
}
