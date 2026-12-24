import { spawn } from 'node:child_process'
import { createInterface } from 'node:readline'
import { fileURLToPath } from 'node:url'

// Only the local launcher selects the build. No web request can enable the
// desktop. The packaged host separately asks for consent on the Mac.
export function createNative(publish, desktop = false) {
  const path = desktop ? '../../.build/app/Duplix.app/Contents/MacOS/Duplix' : '../../.build/g2-host'
  const executable = fileURLToPath(new URL(path, import.meta.url))
  const child = spawn(executable, desktop ? ['--companion-stdio'] : [], { stdio: ['pipe', 'pipe', 'inherit'] })
  const pending = new Map()
  let cursor = 0
  let closed = false
  function close() {
    if (closed) return
    closed = true
    child.stdin.end()
    for (const resolve of pending.values()) resolve(503)
    pending.clear()
    publish({ revoked: true, kind: 'notice', title: '已断开', text: '请重新启动模拟器', hints: [] })
  }
  child.once('error', close)
  child.once('exit', close)
  child.stdin.on('error', close)
  createInterface({ input: child.stdout }).on('line', (line) => {
    if (closed) return
    try {
      const { state, id, accepted, revoked } = JSON.parse(line)
      if (revoked) return close()
      if (state.cursor > cursor) {
        cursor = state.cursor
        publish(state)
      }
      pending.get(id)?.(accepted ? 200 : 409)
    } catch {
      close()
    }
  })
  function command(c) {
    if (closed) return 503
    if (!['submit', 'stop', 'select', 'back', 'reset'].includes(c.action) || typeof c.id !== 'string' || !c.id) return 400
    if (c.version !== 1 || !Number.isSafeInteger(c.cursor) || c.cursor < 0 ||
        !['session', 'task', 'value'].every(k => typeof c[k] === 'string') ||
        (c.run != null && typeof c.run !== 'string')) return 400
    if (pending.has(c.id)) return 409
    if (pending.size >= 16 && c.action !== 'stop') return 429
    if (pending.size >= 32) return 429
    return new Promise((resolve) => {
      const timer = setTimeout(() => finish(504), c.action === 'stop' ? 900 : 3000)
      function finish(status) {
        clearTimeout(timer)
        pending.delete(c.id)
        resolve(status)
      }
      pending.set(c.id, finish)
      child.stdin.write(JSON.stringify(c) + '\n')
    })
  }
  return { command, close }
}
