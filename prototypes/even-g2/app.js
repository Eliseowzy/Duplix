import { draw, connect } from './display.js'
const $ = (s) => document.querySelector(s)
const field = $('textarea'),
  canvas = $('canvas'),
  status = $('#connection')
const g2 = new URLSearchParams(location.search).has('g2')
const phases = {
  idle: '等待指令',
  running: '执行中',
  list: '请选择',
  detail: '可以继续追问',
  choice: '等待确认',
  card: '已回答',
  notice: '任务结束',
}
let flush,
  hints = '',
  timer,
  composing = false,
  chain = Promise.resolve()
function error(e) {
  status.textContent = '连接异常，请刷新'
  console.error(String(e))
}
const ticket = location.hash.slice(1)
const query = ticket ? '?ticket=' + encodeURIComponent(ticket) : ''
let current, unconfirmedStop, selectedId
function send(action, value = '') {
  if (ticket && (!current || !['submit', 'stop', 'select', 'back', 'reset'].includes(action))) return
  const command = { action, value }
  if (ticket) Object.assign(command, {
    version: 1, id: crypto.randomUUID(), session: current.session,
    task: current.task, run: current.run, cursor: current.cursor, questionID: current.questionID,
  })
  async function transmit() {
    const res = await fetch('/action' + query, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(command),
      signal: AbortSignal.timeout(action === 'stop' ? 1000 : 3500),
    })
    if (!res.ok) throw Error('HTTP ' + res.status)
  }
  if (action === 'stop') {
    if (ticket && unconfirmedStop?.run && unconfirmedStop.run === current.run) Object.assign(command, unconfirmedStop)
    unconfirmedStop = command
    transmit().then(() => {
      if (unconfirmedStop === command) unconfirmedStop = undefined
    }).catch(() => {
      if (unconfirmedStop === command) status.textContent = '停止尚未确认，请核对当前状态'
    })
  } else chain = chain.then(transmit).catch(error)
}
function control(action) {
  if (ticket && current?.kind === 'card' && action === 'click') return send('reset')
  if (ticket && current?.kind === 'list') {
    if (action === 'up' || action === 'down') {
      const delta = action === 'up' ? -1 : 1
      current.index = Math.max(0, Math.min(current.items.length - 1, current.index + delta))
      selectedId = current.items[current.index].id
      display(current)
      return
    }
    if (action === 'click') return send('select', current.items[current.index].id)
  }
  if (ticket && current?.kind === 'detail' && action === 'click') return send('back')
  if (ticket && current?.kind === 'detail' && (action === 'up' || action === 'down')) {
    current.page = (current.page || 0) + (action === 'up' ? -1 : 1)
    display(current)
    return
  }
  if (ticket && current?.kind === 'list' && action === 'back') return send('reset')
  if (ticket && action === 'back' && current?.kind !== 'detail') {
    field.value = ''
    $('#send').disabled = true
    field.focus()
    return
  }
  if (['reset', 'stop', 'back', 'submit'].includes(action)) {
    clearTimeout(timer)
    field.value = ''
    $('#send').disabled = true
  }
  field.focus()
  send(action)
}
function submit(value) {
  if (!value.trim()) return
  clearTimeout(timer)
  field.value = ''
  $('#send').disabled = true
  field.focus()
  send('submit', value)
}
$('form').onsubmit = (e) => {
  e.preventDefault()
  submit(field.value)
}
field.oncompositionstart = () => (composing = true)
field.oncompositionend = () => (composing = false)
field.oninput = () => {
  $('#send').disabled = !field.value.trim()
  clearTimeout(timer)
  timer = setTimeout(() => send('draft', field.value), 85)
}
let escapeAt = 0
document.addEventListener('keydown', (e) => {
  if (
    e.isComposing ||
    composing ||
    e.keyCode === 229 ||
    e.metaKey ||
    e.ctrlKey ||
    e.altKey ||
    e.shiftKey
  )
    return
  if (e.key === 'Enter' && e.target.tagName !== 'BUTTON') {
    e.preventDefault()
    if (field.value) submit(field.value)
    else control('click')
  } else if (e.key === 'Escape') {
    e.preventDefault()
    const now = Date.now()
    control(now - escapeAt < 450 ? 'stop' : 'back')
    escapeAt = now
  } else if (!field.value && ['ArrowUp', 'ArrowDown'].includes(e.key)) {
    e.preventDefault()
    control(e.key === 'ArrowUp' ? 'up' : 'down')
  }
})
document
  .querySelectorAll('[data-action]')
  .forEach((b) => (b.onclick = () => control(b.dataset.action)))
function display(s) {
  draw(canvas, s)
  if (flush) flush().catch(error)
  $('#phase').textContent = s.draft ? '正在输入' : phases[s.kind]
  $('.status').classList.toggle('busy', s.kind === 'running' || !!s.draft)
  $('#label').textContent = s.kind === 'idle' ? '试试这些指令' : '继续操作'
  if (hints === JSON.stringify(s.hints)) return
  hints = JSON.stringify(s.hints)
  $('#hints').replaceChildren(
    ...s.hints.map((q) => {
      const button = document.createElement('button')
      button.textContent = q
      button.onclick = () => submit(q)
      return button
    }),
  )
}
const source = new EventSource('/events' + query)
source.onmessage = (e) => {
  const next = JSON.parse(e.data)
  if (ticket && next.revoked) {
    source.close()
    current = selectedId = unconfirmedStop = undefined
    field.value = ''
    display({ kind: 'idle', hints: [] })
    status.textContent = '连接已撤销'
    return
  }
  if (ticket && current && next.session === current.session && next.cursor < current.cursor) return
  if (ticket && next.kind === 'list') next.index = Math.max(0, next.items.findIndex((i) => i.id === selectedId))
  if (ticket && next.kind === 'detail' && current?.kind === 'detail' && current.item === next.item) next.page = current.page
  if (ticket && current?.session !== next.session) { selectedId = undefined; unconfirmedStop = undefined }
  current = next
  display(next)
}
source.onerror = () => {
  if (ticket) {
    current = undefined
    display({ kind: 'idle', hints: [] })
  }
  status.textContent = '正在重连'
}
source.onopen = () =>
  (status.textContent = g2 ? (flush ? '● G2 已连接' : '连接 G2…') : '● 浏览器预览')
if (g2) {
  connect(canvas, control)
    .then((render) => {
      flush = render
      status.textContent = '● G2 已连接'
      return flush()
    })
    .catch(error)
} else $('#preview').hidden = false
