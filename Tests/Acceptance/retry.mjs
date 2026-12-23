// The independent recipient counts actual URLSession requests, including late responses.
import { createServer } from 'node:http'
import { once } from 'node:events'
import { execFile } from 'node:child_process'
import { promisify } from 'node:util'
import { setTimeout as delay } from 'node:timers/promises'
import { strict as assert } from 'node:assert'

for (const [mode, expected] of [['retry', 2], ['empty', 1], ['cancel', 1], ['late', 1], ['exhausted', 2]]) {
  let sends = 0, delivered = 0
  const server = createServer(async (req, res) => {
    assert.equal(req.method, 'POST')
    assert.equal(req.url, '/v1/responses')
    const attempt = ++sends
    for await (const _ of req) { /* Discard synthetic input; never log it. */ }
    if (mode === 'late') await delay(850)
    const status = mode === 'late' || (mode === 'retry' && attempt === 2) ? 200 : (attempt === 1 ? 503 : 429)
    const payload = status === 200 ? {
      id: 'receipt', status: 'completed', error: null,
      output: [{ type: 'function_call', call_id: 'end', name: 'finish_task', arguments: '{"message":"done"}' }]
    } : { error: {code: 'retry'} }
    res.writeHead(status, { 'Content-Type': 'application/json' })
    res.end(JSON.stringify(payload))
    delivered++
  }).listen(0, '127.0.0.1')
  try {
    await once(server, 'listening')
    const { stdout } = await promisify(execFile)('.build/g2-host',
      ['--retry-probe', String(server.address().port), mode], {timeout: 12000})
    if (mode === 'late') await delay(1000)
    assert.equal(sends, expected, mode)
    assert.equal(delivered, sends)
    assert.deepEqual(JSON.parse(stdout), {completed: mode === 'retry', writes: 0})
    console.log('PASS', mode, 'recipient requests', sends, 'virtual writes 0')
  } finally {
    server.closeAllConnections()
    server.close()
  }
}
