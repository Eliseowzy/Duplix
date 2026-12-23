// Two independent memory-only sessions. The replacement must not know the first task.
import { createNative } from '../../prototypes/even-g2/native.mjs'
import { strict as assert } from 'node:assert'
import { setTimeout as delay } from 'node:timers/promises'

let a, b
const first = createNative(state => { a = state })
const until = async predicate => {
  for (let i = 0; i < 180; ++i) {
    if (predicate()) return
    await delay(20)
  }
  assert.fail('state timeout')
}
const submit = s => ({version: 1, id: 'one', session: s.session, task: s.task, run: s.run, cursor: s.cursor, action: 'submit', value: 'test'})
let next
try {
  await until(() => a?.session)
  const command = submit(a)
  assert.equal(await first.command(command), 200)
  await until(() => a?.question)
  const old = a
  first.close()
  next = createNative(state => { b = state })
  await until(() => b?.session)
  assert.notEqual(b.session, old.session)
  assert.equal(await next.command(command), 409)
  assert.equal(await next.command({...submit(old), session: b.session}), 409)
  assert.equal(await next.command({...submit(b), cursor: -1}), 400)
  assert.equal(b.kind, 'idle')
  assert.equal(await next.command(submit(b)), 200)
  await until(() => b?.question)
  assert.notEqual(old.task, b.task)
  assert.notEqual(old.run, b.run)
  assert.equal(await next.command({...submit(b), id: 'close', action: 'stop', value: ''}), 200)
  await until(() => b.title === '已停止')
  console.log('PASS stale session and Task rejected after isolated memory restart, new work accepted and stopped')
} finally {
  first.close()
  next?.close()
}
