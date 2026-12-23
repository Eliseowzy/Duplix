import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createNative } from '../../prototypes/even-g2/native.mjs'
import { setTimeout as sleep } from 'node:timers/promises'

test('G2 and native operator share task, question and stop', async (t) => {
  let current
  const native = createNative((s) => { current = s })
  t.after(native.close)
  async function until(predicate) {
    for (let i = 0; i < 200; i++) {
      if (current && predicate(current)) return current
      await sleep(20)
    }
    assert.fail(JSON.stringify(current))
  }
  const send = (id, action, value = '') => ({
    id, version: 1, session: current.session, task: current.task,
    cursor: current.cursor, action, value,
  })
  await until((s) => s.kind === 'idle')
  const start = send('one', 'submit', '检查 GitHub 消息')
  assert.equal(await native.command({ ...start, session: 'other' }), 409)
  assert.equal(await native.command(start), 200)
  const task = current.task
  assert.equal(await native.command(start), 200)
  assert.equal(current.task, task)
  assert.equal(await native.command({ ...start, value: 'wrong' }), 409)
  await until((s) => s.question)
  const answer = send('two', 'submit', 'Duplix')
  assert.equal(await native.command(answer), 200)
  assert.equal(await native.command({ ...answer, id: 'late' }), 409)
  await until((s) => s.kind === 'card')
  assert.match(current.text, /2 条/)
  assert.equal(await native.command(send('three', 'submit', '新任务')), 200)
  assert.notEqual(current.task, task)
  const stop = send('stop', 'stop')
  assert.equal(await native.command(stop), 200)
  assert.equal(await native.command(stop), 200)
  await sleep(250)
  assert.equal(current.title, '已停止')
})
