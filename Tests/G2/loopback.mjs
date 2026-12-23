import { test } from 'node:test'
import { once } from 'node:events'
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
  const times = []
  for (let i = 0; i < 30; i++) {
    const state = await view()
    if (i) {
      assert.equal(await post({ ...submit, id: 'new-' + i, cursor: state.cursor, task: state.task }), 200)
    }
    const task = (await view()).task
    const start = performance.now()
    assert.equal(await post({ ...submit, id: 'stop-' + i, task, action: 'stop', value: '' }), 200)
    times.push(performance.now() - start)
    assert.equal((await view()).title, '已停止')
  }
  times.sort((a, b) => a - b)
  t.diagnostic('G2 stop acceptance ms (n=30) P50/P95/max ' + [times[14], times[28], times[29]].map(n => n.toFixed(2)).join('/'))
  assert.ok(times[28] < 250 && times[29] < 1000)
})
