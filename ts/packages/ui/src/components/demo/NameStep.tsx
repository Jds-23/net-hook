import { useId, useState } from 'react'
import { Input } from '@/components/ui/input.tsx'
import { setFlow, useDemoFlow } from '@/lib/demoFlow.ts'
import { Bento, Cta, StepFrame, Tile } from './common.tsx'

const VALID = /^[A-Z0-9]{1,5}$/

const PLAN = [
  ['Name', 'Your name becomes a token pair and a fresh pool.'],
  ['Accounts', 'Two burner accounts: you are the LP, the curator runs the vault.'],
  ['Pool', 'The curator deploys your tokens, a 0.30% pool on the Net hook and a vault.'],
  ['Deposit', 'You approve the vault and deposit both tokens in one userOp.'],
  ['Market', 'The trader sells and buys back each round; the hook meters the LVR.'],
  ['Payout', 'After the price window you withdraw; the curator takes a cut of the excess.'],
  ['Result', 'Your fees, LVR and payout against the full-range benchmark.'],
] as const

export function NameStep() {
  const flow = useDemoFlow()
  const id = useId()
  const [value, setValue] = useState(flow.name)
  const name = value.toUpperCase()
  const valid = VALID.test(name)
  const submit = () => valid && setFlow({ name, step: 'intro' })

  return (
    <StepFrame
      index={1}
      title="What should we call you?"
      lead="Your name becomes your own token pair: NAME and xNAME, in a fresh Uniswap v4 pool on the Net hook."
    >
      <Bento className="md:h-auto md:auto-rows-auto">
        <Tile variant="accent" title="Your token" className="md:col-span-7">
          <form
            className="flex flex-col gap-4"
            onSubmit={(e) => {
              e.preventDefault()
              submit()
            }}
          >
            <div className="flex flex-col gap-2 text-sm">
              <label htmlFor={id} className="text-th_base-secondary">
                1 to 5 letters or digits
              </label>
              <Input
                id={id}
                autoFocus
                value={name}
                maxLength={5}
                spellCheck={false}
                autoComplete="off"
                aria-invalid={value !== '' && !valid}
                onChange={(e) => setValue(e.target.value.replace(/[^a-z0-9]/gi, '').toUpperCase())}
                className="h-16 max-w-[320px] font-display font-bold text-4xl uppercase tracking-[0.08em] md:text-4xl"
                placeholder="ALICE"
              />
            </div>
            <p className="min-h-5 text-sm text-th_base-secondary">
              {valid && (
                <>
                  Your tokens: <span className="font-bold text-th_base">{name}</span> and{' '}
                  <span className="font-bold text-th_base">x{name}</span>
                </>
              )}
            </p>
            <Cta onClick={submit} disabled={!valid}>
              Continue
            </Cta>
          </form>
        </Tile>
        <Tile variant="alt" title="What happens next" className="md:col-span-5">
          <ol className="flex flex-col">
            {PLAN.map(([label, text], i) => (
              <li
                key={label}
                className="flex gap-3 border-th_separator border-b border-dashed py-1.5 last:border-b-0"
              >
                <span className="w-5 flex-none font-display font-bold text-th_accent text-xs">{i + 1}</span>
                <span className="w-20 flex-none font-display font-bold text-th_base text-xs uppercase tracking-[0.06em]">
                  {label}
                </span>
                <span className="min-w-0 text-th_base-secondary text-xs">{text}</span>
              </li>
            ))}
          </ol>
        </Tile>
      </Bento>
    </StepFrame>
  )
}
