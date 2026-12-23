import { test } from 'node:test'
import { once } from 'node:events'
import { request } from 'node:http'
import { strict as assert } from 'node:assert'
import { setTimeout as delay } from 'node:timers/promises'

test('authenticated event stream reattaches without restarting work', async (t) => {
  process.env.DUPLIX_SIMULATION = '1'
  process.env.PORT = '0'
  const { server, ticket } = await import('../../prototypes/even-g2/server.mjs')
  if (!server.listening) await once(server, 'listening')
  const base = 'http://127.0.0.1:' + server.address().port
  t.after(() => { server.closeAllConnections(); server.close() })
  const headers = { 'Content-Type': 'application/json' }
  async function view() {
    const res = await fetch(base + '/events?ticket=' + ticket, { signal: AbortSignal.timeout(3000) })
    assert.equal(res.status, 200)
    const reader = res.body.getReader()
    const packet = await reader.read()
    await reader.cancel()
    return JSON.parse(new TextDecoder().decode(packet.value).split('\n')[0].slice(6))
  }
  assert.equal((await fetch(base + '/events')).status, 403)
  assert.equal((await fetch(base + '/events?ticket=unknown')).status, 403)
  const post = (body) => fetch(base + '/action?ticket=' + ticket, {
    method: 'POST', headers, body: JSON.stringify(body), signal: AbortSignal.timeout(2000),
  }).then(async res => { await res.text(); return res.status })
  const initial = await view()
  const submit = { session: initial.session, version: 1, id: 'initial', action: 'submit',
                   task: '', cursor: initial.cursor, value: '检查 GitHub 消息' }
  assert.equal(await post(submit), 200)
  const running = await view()
  assert.equal(await post(submit), 200)
  await delay(350)
  const waiting = await view()
  assert.equal(waiting.task, running.task)
  assert.equal(waiting.question, true)
  assert.deepEqual(await view(), waiting)
  // Hold an incomplete ordinary command and fill the entire subscription pool.
  // Neither path may take the cancellation slot.
  const ordinary = request(base + '/action?ticket=' + ticket, { method: 'POST', headers })
  ordinary.on('error', () => {})
  ordinary.write('{')
  const streams = []
  try {
    for (let i = 0; i < 16; i++) {
      const stream = await fetch(base + '/events?ticket=' + ticket, { signal: AbortSignal.timeout(4000) })
      assert.equal(stream.status, 200)
      streams.push(stream)
    }
    assert.equal((await fetch(base + '/events?ticket=' + ticket)).status, 429)
    const stop = { ...submit, id: 'priority', action: 'stop', value: '', task: waiting.task, run: waiting.run }
    const start = performance.now()
    assert.equal(await post(stop), 200)
    const elapsed = performance.now() - start
    assert.ok(elapsed < 1000)
    t.diagnostic('G2 saturated stop ms ' + elapsed.toFixed(2))
    assert.equal(await post(stop), 200)
    assert.equal(await post({ ...stop, value: 'different' }), 409)
  } finally {
    ordinary.destroy()
    await Promise.all(streams.map((stream) => stream.body.cancel()))
  }
  await delay(80)
  const times = [], visible = [], cleaned = []
  for (let i = 0; i < 30; i++) {
    let state = await view()
    for (let j = 0; state.stopping && j < 100; j++) { await delay(10); state = await view() }
    const submitted = performance.now()
    {
      assert.equal(await post({ ...submit, id: 'new-' + i, cursor: state.cursor, task: state.task, run: state.run }), 200)
    }
    const { task, run } = await view()
    visible.push(performance.now() - submitted)
    const start = performance.now()
    assert.equal(await post({ ...submit, id: 'stop-' + i, task, run, action: 'stop', value: '' }), 200)
    times.push(performance.now() - start)
    const accepted = performance.now()
    let final = await view()
    for (let j = 0; final.stopping && j < 100; j++) { await delay(10); final = await view() }
    assert.equal(final.title, '已停止')
    cleaned.push(performance.now() - accepted)
  }
  for (const [label, data] of [['submit to snapshot', visible], ['accepted to clean', cleaned]]) {
    data.sort((a, b) => a - b)
    t.diagnostic('G2 ' + label + ' ms (n=30) P50/P95/max ' + [data[14], data[28], data[29]].map(n => n.toFixed(2)).join('/'))
    assert.ok(data[29] < 1000)
  }
  times.sort((a, b) => a - b)
  t.diagnostic('G2 stop acceptance ms (n=30) P50/P95/max ' + [times[14], times[28], times[29]].map(n => n.toFixed(2)).join('/'))
  assert.ok(times[28] < 250 && times[29] < 1000)
})
