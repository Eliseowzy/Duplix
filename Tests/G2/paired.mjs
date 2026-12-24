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
    run: current.run, cursor: current.cursor, questionID: current.questionID, action, value,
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
  assert.ok(answer.questionID)
  assert.equal(await native.command({ ...answer, id: 'wrong-question', questionID: 'old' }), 409)
  assert.equal(await native.command(answer), 200)
  assert.equal(await native.command({ ...answer, id: 'late' }), 409)
  await until((s) => s.kind === 'list')
  assert.match(current.text, /2 条/)
  const item = current.items[1].id
  const select = send('detail', 'select', item)
  assert.equal(await native.command({ ...select, run: 'other' }), 409)
  assert.equal(await native.command(select), 200)
  assert.equal(current.item, item)
  assert.equal(current.kind, 'detail')
  assert.equal(await native.command(send('back', 'back')), 200)
  assert.equal(current.items[1].id, item)
  assert.equal(await native.command({ ...select, id: 'stale' }), 409)
  assert.equal(await native.command(send('three', 'submit', '新任务')), 200)
  assert.notEqual(current.task, task)
  const stop = send('stop', 'stop')
  assert.equal(await native.command(stop), 200)
  assert.equal(await native.command(stop), 200)
  await sleep(250)
  assert.equal(current.title, '已停止')
})

import { spawn } from 'node:child_process'
import { createInterface } from 'node:readline'
import { mkdtemp, mkdir, writeFile, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

test('desktop lease fences competing processes, legacy peers and late input', { timeout: 10000 }, async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'duplix-lease-'))
  const legacy = join(root, 'legacy')
  const children = []
  t.after(async () => {
    for (const child of children) child.stdin.end()
    await rm(root, { recursive: true, force: true })
  })
  function open() {
    const child = spawn('.build/g2-host', ['--lease-test', root])
    children.push(child)
    const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]()
    return async (cmd) => {
      if (cmd) child.stdin.write(cmd + '\n')
      return JSON.parse((await lines.next()).value)
    }
  }
  const a = open()
  assert.ok((await a()).ready)
  assert.equal((await open()()).ready, false)
  assert.ok((await a('dispatch')).permitted)
  const other = join(root, 'another-installation')
  await mkdir(other)
  const old = spawn(process.execPath, ['--input-type=module', '-e', [
    "import {writeFileSync, unlinkSync} from 'node:fs'",
    "writeFileSync('../legacy', String(process.pid))",
    "writeFileSync('../v0-profile', 'replaced')",
    "writeFileSync('../v0-key', 'replaced')",
    "console.log('ready')",
    "process.stdin.on('end', () => unlinkSync('../legacy')).resume()",
  ].join(';')], { cwd: other })
  children.push(old)
  const ready = createInterface({input: old.stdout})[Symbol.asyncIterator]()
  assert.equal((await ready.next()).value, 'ready')
  assert.equal(await readFile(legacy, 'utf8'), String(old.pid))
  for (const input of ['v0-profile', 'v0-key']) assert.equal(await readFile(join(root, input), 'utf8'), 'replaced')
  assert.equal((await a('dispatch')).permitted, false)
  assert.equal((await a('release')).permitted, false)
  assert.equal((await open()()).ready, false)
  const done = new Promise(resolve => old.once('exit', resolve))
  old.stdin.end()
  assert.equal(await done, 0)
  const b = open()
  assert.ok((await b()).ready)
  assert.equal((await a('late')).permitted, false)
  assert.ok((await b('dispatch')).permitted)
})

import { readdir, readFile } from 'node:fs/promises'
import { execFile } from 'node:child_process'
import { promisify } from 'node:util'

test('AX ownership, partial write, question recovery and erasure across process death', async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'duplix-recovery-'))
  t.after(() => rm(root, { recursive: true, force: true }))
  const step = async (name, code = 0) => {
    const status = await promisify(execFile)('.build/g2-host', ['--recovery-probe', name, root], { timeout: 8000 })
      .then(() => 0, (err) => err.code)
    assert.equal(status, code, name)
  }
  const pending = async () => JSON.parse(await readFile(join(root, 'intent.json'))).length
  const changes = async () => (await readdir(root)).filter((x) => x.endsWith('.restored')).length
  const value = join(root, 'virtual-attribute')
  await step('write-failure')
  assert.ok(!(await readdir(root)).includes('virtual-attribute'))
  await step('unconfirmed', 73)
  await step('restore')
  assert.equal(await pending(), 1)
  await step('pid-reused')
  assert.equal(await pending(), 0)
  await step('confirmed', 73)
  await writeFile(value, 'third-party')
  await step('restore')
  assert.equal(await readFile(value, 'utf8'), 'third-party')
  assert.equal(await changes(), 0)
  await step('confirmed', 73)
  await step('restore-failure')
  assert.equal(await pending(), 1)
  await step('restore')
  await step('restore')
  assert.equal(await changes(), 1)
  assert.equal(await readFile(value, 'utf8'), 'disabled')
  await step('ask', 73)
  await step('retire-history', 73)
  await step('retire-journal', 73)
  await step('verify-retired')
  await step('answer')
  await step('answer', 72)
  await step('delete-start', 73)
  await step('delete-finish')
  assert.deepEqual(await readdir(join(root, 'recovery')), [])
  await step('blocked', 73)
  await step('answer', 72)
})
