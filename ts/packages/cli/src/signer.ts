import { readFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { createInterface } from 'node:readline/promises'
import { Keystore } from 'ox'
import type { Hex } from 'viem'
import { type PrivateKeyAccount, privateKeyToAccount } from 'viem/accounts'

export type SignerSource = {
  privateKey?: string
  account?: string
  env: { PRIVATE_KEY?: string; ETH_PASSWORD?: string }
}

/** `--private-key` / `PRIVATE_KEY`, else the Foundry keystore `--account` (password from `ETH_PASSWORD` or a prompt). */
export async function resolveSigner({ privateKey, account, env }: SignerSource): Promise<PrivateKeyAccount> {
  const pk = privateKey ?? env.PRIVATE_KEY
  if (pk) return privateKeyToAccount(pk as Hex)
  if (!account)
    throw new Error('no signer: set PRIVATE_KEY, pass --private-key, or --account <foundry keystore>')
  const keystore = JSON.parse(await readFile(join(homedir(), '.foundry', 'keystores', account), 'utf8'))
  const password = env.ETH_PASSWORD ?? (await prompt(`password for ${account}: `))
  const key = await Keystore.toKeyAsync(keystore, { password })
  return privateKeyToAccount(Keystore.decrypt(keystore, key))
}

async function prompt(question: string) {
  const rl = createInterface({ input: process.stdin, output: process.stderr, terminal: true })
  const write = (rl as unknown as { _writeToOutput: (s: string) => void })._writeToOutput.bind(rl)
  ;(rl as unknown as { _writeToOutput: (s: string) => void })._writeToOutput = (s) => {
    if (s.startsWith(question)) write(s)
  }
  try {
    return await rl.question(question)
  } finally {
    rl.close()
    process.stderr.write('\n')
  }
}
