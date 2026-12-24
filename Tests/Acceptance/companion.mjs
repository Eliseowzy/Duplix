// Packaged diagnostic runs the same framing, without granting desktop access.
import { spawn } from 'node:child_process'
import { createInterface } from 'node:readline'
import { strict as assert } from 'node:assert'

const host = spawn(process.argv[2], ['--companion-check'], { timeout: 8000 })
const exit = new Promise(resolve => host.once('exit', resolve))
try {
  const input = createInterface({ input: host.stdout })[Symbol.asyncIterator]()
  const next = async () => JSON.parse((await input.next()).value)
  const { state } = await next()
  assert.equal(state.kind, 'idle')
  assert.ok(state.session && state.cursor)
  host.stdin.write(JSON.stringify({ id: 'test', action: 'submit', task: '', value: 'synthetic',
    version: 1, session: state.session, cursor: state.cursor }) + '\n')
  const reply = await next()
  assert.equal(reply.accepted, false)
  assert.deepEqual(reply.state, state)
  host.stdin.end()
  assert.equal(await exit, 0)
  console.log('PASS packaged companion, no approval no work')
} finally {
  host.stdin.end()
}
