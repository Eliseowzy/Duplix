// Opt-in native Mac preview. Only captures the SDK's synthetic glasses framebuffer.
import { spawn } from 'node:child_process'
import { once } from 'node:events'
import { mkdtemp, writeFile } from 'node:fs/promises'
import { createServer } from 'node:net'
import { fileURLToPath } from 'node:url'
import { strict as assert } from 'node:assert'
import { setTimeout as sleep } from 'node:timers/promises'

const folder = await mkdtemp(fileURLToPath(new URL('../../.build/g2-preview-', import.meta.url)))
console.log('Preview', folder)
const probe = createServer().listen(0, '127.0.0.1')
await once(probe, 'listening')
const port = probe.address().port
await new Promise(resolve => probe.close(resolve))
Object.assign(process.env, { DUPLIX_SIMULATION: '1', DUPLIX_SIMULATION_UI: '1', DUPLIX_DEMO_CHECK: '1', PORT: '0' })
const host = await import('../../prototypes/even-g2/server.mjs')
if (!host.server.listening) await once(host.server, 'listening')
const sdk = fileURLToPath(new URL('../../prototypes/even-g2/node_modules/@evenrealities/sim-darwin-arm64/bin/evenhub-simulator', import.meta.url))
const preview = spawn(sdk, [host.url + '/?g2#' + host.ticket, '--automation-port', String(port), '--config', folder + '/config.toml'], { cwd: folder, stdio: 'ignore' })
const headers = { 'Content-Type': 'application/json' }
const rpc = (endpoint, data) => fetch('http://127.0.0.1:' + port + '/api/' + endpoint, {
  ...(data && { method: 'POST', headers, body: JSON.stringify(data) }), signal: AbortSignal.timeout(2000)
})
async function view() {
  const res = await fetch(host.url + '/events?ticket=' + host.ticket, { signal: AbortSignal.timeout(3000) })
  assert.equal(res.status, 200)
  const reader = res.body.getReader()
  const packet = await reader.read()
  await reader.cancel()
  return JSON.parse(new TextDecoder().decode(packet.value).split('\n')[0].slice(6))
}
let id = 0
async function submit(s, value, status = 200) {
  const res = await fetch(host.url + '/action?ticket=' + host.ticket, {
    method: 'POST', headers, signal: AbortSignal.timeout(2500),
    body: JSON.stringify({ version: 1, session: s.session, id: String(++id), action: 'submit',
                           task: s.task, run: s.run, cursor: s.cursor, value })
  })
  await res.text()
  assert.equal(res.status, status)
}
async function until(label, predicate) {
  for (let i = 0; i < 90; ++i) {
    const state = await view()
    if (predicate(state)) {
      console.log(label, state.kind, state.cursor)
      return state
    }
    await sleep(60)
  }
  assert.fail(label + ' timed out')
}
async function capture(label) {
  await sleep(550)
  const image = Buffer.from(await (await rpc('screenshot/glasses')).arrayBuffer())
  assert.equal(image.readUInt32BE(16), 576)
  assert.equal(image.readUInt32BE(20), 288)
  await writeFile(folder + '/' + label + '.png', image)
  return image
}
async function gesture(action) {
  assert.ok((await rpc('input', {action})).ok)
  await sleep(180)
}
try {
  for (let i = 0; i < 100; i++) {
    assert.equal(preview.exitCode, null, 'SDK exited')
    if (await rpc('ping').then(r => r.ok, () => false)) break
    await sleep(100)
  }
  await sleep(1800)
  const idle = await capture('idle')
  await submit(await view(), '查询项目')
  const pending = await until('G2 submission', s => s.question)
  assert.ok(!idle.equals(await capture('prompt')))
  const list = await until('Mac answer', s => s.kind === 'list')
  assert.equal(list.task, pending.task)
  await submit(pending, 'late', 409)
  const first = await capture('list')
  await gesture('down')
  assert.ok(!first.equals(await capture('selection')))
  await gesture('click')
  await until('G2 selection', s => s.item === list.items[1].id)
  await capture('detail')
  await gesture('click')
  const back = await until('G2 back', s => s.kind === 'list')
  await submit(back, '模拟确认')
  const local = await until('local only', s => s.text === '请回到 Mac 核对操作')
  await submit(local, 'allow', 409)
  await capture('local')
  const done = await until('changed target, zero virtual writes', s => ['list','card'].includes(s.kind))
  await submit(done, '等待停止')
  await until('waiting', s => s.question)
  await sleep(500)
  await gesture('long_press')
  await until('G2 stop', s => s.title === '已停止')
  await capture('stopped')
  console.log('PASS paired Mac and G2')
} finally {
  preview.kill('SIGTERM')
  host.server.closeAllConnections()
  host.server.close()
}
