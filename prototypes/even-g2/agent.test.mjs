import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createAgent } from './agent.mjs'

function session() {
  const queue = []
  let state
  const act = createAgent(
    (s) => {
      state = s
    },
    (run, time) => queue.push({ time, run }),
  )
  return {
    act,
    get state() {
      return state
    },
    type(q) {
      act('submit', q)
    },
    finish() {
      queue.sort((a, b) => a.time - b.time)
      while (queue.length) queue.shift().run()
    },
  }
}
test('typed draft, ordinal, cause, plan and contextual note', () => {
  const s = session()
  s.act('draft', '帮我看看')
  assert.equal(s.state.draft, '帮我看看')
  s.type('帮我看看最近的 GitHub 消息')
  assert.equal(s.state.draft, '')
  s.finish()
  s.type('第三个')
  assert.equal(s.state.title, 'MiniSkydive')
  s.type('哪次提交导致的？')
  assert.match(s.state.text, /a17c2e/)
  s.type('只生成修复方案，先不要改代码')
  assert.match(s.state.text, /canImport/)
  s.type('记下来，明天处理')
  s.finish()
  assert.equal(s.state.kind, 'idle')
  s.type('查看备忘录')
  s.act('click')
  assert.match(s.state.text, /MiniSkydive.*canImport.*明天处理/)
  s.act('reset')
  s.type('查看备忘录')
  assert.match(s.state.text, /还没有/)
})
test('change scope while running and go back to the filtered results', () => {
  const s = session()
  s.type('整理邮件')
  s.type('只看 GitHub 的')
  s.finish()
  assert.equal(s.state.items.length, 1)
  assert.equal(s.state.source, '邮件')
  s.act('click')
  assert.equal(s.state.title, 'GitHub')
  s.act('back')
  assert.equal(s.state.kind, 'list')
  s.type('显示全部')
  s.finish()
  assert.equal(s.state.items.length, 3)
})
test('stop cancels all pending stages and reset clears a draft', () => {
  const s = session()
  s.type('看看 GitHub')
  s.act('stop')
  assert.equal(s.state.title, '已停止')
  s.finish()
  assert.equal(s.state.kind, 'idle')
  s.act('draft', '邮件')
  s.act('reset')
  assert.equal(s.state.draft, '')
})
test('hardware gestures wrap the list and preserve selection on return', () => {
  const s = session()
  s.act('click')
  s.finish()
  s.act('up')
  assert.equal(s.state.index, 2)
  s.act('click')
  assert.equal(s.state.title, 'MiniSkydive')
  s.act('back')
  assert.equal(s.state.index, 2)
  s.act('down')
  assert.equal(s.state.index, 0)
})
test('missing project is clarified and old timers cannot overwrite the answer', () => {
  const s = session()
  s.type('给一个修复方案')
  assert.equal(s.state.kind, 'choice')
  s.type('第三个')
  assert.match(s.state.text, /canImport/)
  s.type('记下来')
  s.type('帮我看看 GitHub')
  s.finish()
  assert.equal(s.state.kind, 'list')
  assert.equal(s.state.title, 'GitHub')
})
