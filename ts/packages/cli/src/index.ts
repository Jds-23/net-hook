import { Cli } from 'incur'
import { registerEvents } from './commands/events.ts'
import { registerReads } from './commands/read.ts'
import { registerWrites } from './commands/write.ts'
import { globals } from './context.ts'

const cli = Cli.create('net', {
  version: '0.0.0',
  description: 'Net hook: LVR meter and NetVault on Unichain Sepolia',
  globals,
})

export type NetCli = typeof cli

registerReads(cli)
registerWrites(cli)
registerEvents(cli)

export default cli
