import { useId, useState } from 'react'
import { Input } from '@/components/ui/input.tsx'
import { setFlow, useDemoFlow } from '@/lib/demoFlow.ts'
import { Cta, StepFrame } from './common.tsx'

const VALID = /^[A-Z0-9]{1,5}$/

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
        {valid && (
          <p className="text-sm text-th_base-secondary">
            Your tokens: <span className="font-bold text-th_base">{name}</span> and{' '}
            <span className="font-bold text-th_base">x{name}</span>
          </p>
        )}
        <Cta onClick={submit} disabled={!valid}>
          Continue
        </Cta>
      </form>
    </StepFrame>
  )
}
