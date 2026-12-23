// Keep the native host's subscriber pool full across 30 distinct Runs.
// One observer consumes every event. The others deliberately never read.
import { strict as assert } from 'node:assert'
import { once } from 'node:events'
import { request, get } from 'node:http'
import { createInterface } from 'node:readline'
import { test } from 'node:test'

test('native stop and drain with 16 occupied streams', { timeout: 30000 }, async t => {
  process.env.DUPLIX_SIMULATION = '1'
  process.env.PORT = '0'
  const { server, ticket } = await import('../../prototypes/even-g2/server.mjs')
  if (!server.listening) await once(server, 'listening')
  const base = 'http://127.0.0.1:' + server.address().port
  const events = base + '/events?ticket=' + ticket
  const action = base + '/action?ticket=' + ticket
  const headers = { 'Content-Type': 'application/json' }
  const clients = []
  t.after(() => {
    for (const req of clients) req.destroy()
    server.closeAllConnections()
    server.close()
  })
  async function connect() {
    const req = get(events, { signal: AbortSignal.timeout(20000) })
    clients.push(req)
    const [response] = await once(req, 'response')
    assert.equal(response.statusCode, 200)
    return response
  }
  const observer = createInterface({ input: await connect() })[Symbol.asyncIterator]()
  async function next(predicate) {
    for (;;) {
      const { value: line, done } = await observer.next()
      assert.ok(!done, 'lost observer')
      if (!line.startsWith('data: ')) continue
      const state = JSON.parse(line.slice(6))
      assert.notEqual(state.title, '已断开')
      if (predicate(state)) return state
    }
  }
  let current = await next(() => true)
  for (let i = 0; i < 15; i++) (await connect()).pause()
  const unfinished = request(action, { method: 'POST', headers })
  clients.push(unfinished)
  unfinished.on('error', () => {})
  unfinished.write('{')
  const stats = { visible: [], accepted: [], clean: [] }
  const runs = new Set()
  async function send(i, op) {
    const { session, task, run, cursor } = current
    const body = JSON.stringify({ session, task, run, cursor, id: op + i, action: op, version: 1,
      value: op === 'submit' ? '检查 GitHub 消息' : '' })
    const r = await fetch(action, { method: 'POST', headers, body, signal: AbortSignal.timeout(2000) })
    await r.text()
    assert.equal(r.status, 200)
  }
  for (let i = 0; i < 30; i++) {
    const extra = await fetch(events, { signal: AbortSignal.timeout(2000) })
    await extra.body.cancel()
    assert.equal(extra.status, 429)
    const start = performance.now()
    await send(i, 'submit')
    current = await next(s => s.cursor > current.cursor && s.run && s.run !== current.run)
    stats.visible.push(performance.now() - start)
    assert.ok(!runs.has(current.run))
    runs.add(current.run)
    const stop = performance.now()
    await send(i, 'stop')
    const accepted = performance.now()
    stats.accepted.push(accepted - stop)
    current = await next(s => s.run === current.run && !s.stopping && s.title === '已停止')
    stats.clean.push(performance.now() - accepted)
  }
  assert.equal(runs.size, 30)
  for (const [label, times] of Object.entries(stats)) {
    times.sort((a, b) => a - b)
    t.diagnostic('G2 full ' + label + ' ms (n=30) P50/P95/max ' +
      [times[14], times[28], times[29]].map(n => n.toFixed(2)).join('/'))
    assert.ok(times[29] < 1000)
  }
  assert.ok(stats.accepted[28] < 250)
})
