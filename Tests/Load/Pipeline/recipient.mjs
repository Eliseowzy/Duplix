// Independent local recipient. No payloads, keys or socket addresses in logs.
import { strict as assert } from 'node:assert'
import { createServer } from 'node:http'
import { createHash } from 'node:crypto'
import { once } from 'node:events'

const digest = data => createHash('sha256').update(data).digest('hex')
const fn = { name: 'finish_task', arguments: '{"message":"done"}' }
const output = [{ type: 'function_call', call_id: 'result', ...fn }]
const answer = { id: 'receipt', status: 'completed', error: null, output }
const chat = { choices: [{ finish_reason: 'tool_calls', message: {
  role: 'assistant', content: null, tool_calls: [{ id: 'result', type: 'function', function: fn }]
} }] }

// Only the test client's uncompressed WebSocket data and close frames.
function websocket(socket, head, receive) {
  let buffer = head
  let parts = []
  function send(event) {
    const data = Buffer.from(JSON.stringify(event))
    assert.ok(data.length < 65536)
    const header = data.length < 126 ? [129, data.length] : [129, 126, data.length >> 8, data.length & 255]
    socket.write(Buffer.concat([Buffer.from(header), data]))
  }
  function read(chunk) {
    buffer = Buffer.concat([buffer, chunk])
    while (buffer.length >= 2) {
      const code = buffer[0] & 15, final = buffer[0] & 128
      if (code === 8) { socket.end(Buffer.from([136, 0])); return }
      assert.ok(buffer[1] & 128)
      assert.equal(code, parts.length > 0 ? 0 : 1)
      let size = buffer[1] & 127
      const offset = size === 127 ? 10 : size === 126 ? 4 : 2
      if (buffer.length < offset + 4) return
      if (offset === 10) size = Number(buffer.readBigUInt64BE(2))
      if (offset === 4) size = buffer.readUInt16BE(2)
      assert.ok(size <= 2000000)
      if (buffer.length < offset + 4 + size) return
      const data = buffer.subarray(offset + 4, offset + 4 + size)
      for (let i = 0; i < data.length; i++) data[i] ^= buffer[offset + (i % 4)]
      parts.push(data)
      buffer = buffer.subarray(offset + 4 + size)
      if (final) {
        receive(JSON.parse(Buffer.concat(parts)), send)
        parts = []
      }
    }
  }
  socket.on('data', read)
  read(Buffer.alloc(0))
}

export async function listen(mode) {
  const seen = [], sockets = new Set()
  const realtime = ['qwen', 'gemini', 'openai'].includes(mode)
  function collect(image, sound = []) {
    const jpeg = Buffer.from(image, 'base64')
    assert.ok(jpeg.length > 50000 && jpeg.length <= 180000)
    assert.equal(jpeg.readUInt16BE(0), 0xffd8)
    assert.equal(jpeg.readUInt16BE(jpeg.length - 2), 0xffd9)
    const audio = sound.map(chunk => Buffer.from(chunk, 'base64'))
    assert.deepEqual(audio.map(chunk => chunk.length), realtime ? [3200, 3200, 1280] : [])
    seen.push([digest(jpeg), audio.length ? digest(Buffer.concat(audio)) : '-', String(jpeg.length)])
  }
  const server = createServer(async (req, res) => {
    assert.ok(!realtime)
    assert.equal(req.method, 'POST')
    assert.equal(req.url, mode === 'chat' ? '/v1/chat/completions' : '/v1/responses')
    const chunks = []
    for await (const chunk of req) chunks.push(chunk)
    const body = JSON.parse(Buffer.concat(chunks))
    const content = (body.messages ?? body.input).flatMap(m => Array.isArray(m.content) ? m.content : [])
    const images = content.filter(part => part.image_url).map(part => part.image_url.url ?? part.image_url)
    assert.equal(images.length, 1)
    const prefix = 'data:image/jpeg;base64,'
    assert.ok(images[0].startsWith(prefix))
    collect(images[0].slice(prefix.length))
    res.writeHead(200, { 'Content-Type': 'application/json' })
    res.end(JSON.stringify(mode === 'chat' ? chat : answer))
  })
  server.on('upgrade', (req, socket, head) => {
    assert.ok(realtime)
    assert.equal(req.url, '/realtime')
    sockets.add(socket)
    socket.on('close', () => sockets.delete(socket))
    socket.on('error', e => { if (e.code !== 'ECONNRESET') throw e })
    const accept = createHash('sha1').update(req.headers['sec-websocket-key'] +
      '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64')
    socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
      'Sec-WebSocket-Accept: ' + accept + '\r\n\r\n')
    const sound = [], images = []
    let commits = 0
    websocket(socket, head, (msg, send) => {
      if (msg.setup) send({ setupComplete: {} })
      if (msg.realtimeInput?.audio) sound.push(msg.realtimeInput.audio.data)
      if (msg.clientContent) {
        for (const part of msg.clientContent.turns[0].parts) {
          if (part.inlineData) images.push(part.inlineData.data)
        }
      }
      if (msg.item) {
        for (const part of msg.item.content) {
          if (part.image_url) {
            const prefix = 'data:image/jpeg;base64,'
            assert.ok(part.image_url.startsWith(prefix))
            images.push(part.image_url.slice(prefix.length))
          }
        }
      }
      if (msg.realtimeInput?.activityEnd) {
        assert.equal(images.length, 1)
        collect(images[0], sound)
        send({ toolCall: { functionCalls: [{ id: 'result', name: fn.name, args: { message: 'done' } }] } })
      }
      if (msg.type === 'session.update') send({ type: 'session.updated' })
      if (msg.audio) sound.push(msg.audio)
      if (msg.image) images.push(msg.image)
      if (msg.type === 'input_audio_buffer.commit') commits++
      if (msg.type === 'response.create') {
        assert.equal(commits, 1)
        assert.equal(images.length, 1)
        collect(images[0], sound)
        send({ type: 'response.done', response: answer })
      }
    })
  })
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  return { port: server.address().port, seen, close() {
    for (const socket of sockets) socket.destroy()
    server.closeAllConnections()
    server.close()
  } }
}
