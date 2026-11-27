import { Instance } from 'prool'

export const FORK_PORT = 8645

export default async function () {
  const anvil = Instance.anvil({
    port: FORK_PORT,
    forkUrl: process.env.FORK_URL ?? 'https://sepolia.unichain.org',
  })
  await anvil.start()
  return () => anvil.stop()
}
