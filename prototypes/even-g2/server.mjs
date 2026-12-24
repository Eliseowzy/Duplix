import { createServer } from 'node:http'
import { readFile } from 'node:fs/promises'
import { createAgent } from './agent.mjs'

import { createNative } from './native.mjs'
import { randomUUID } from 'node:crypto'

const desktop = process.env.DUPLIX_DESKTOP === '1'
if (desktop && process.env.DUPLIX_SIMULATION === '1') throw Error('Choose exactly one host')
export const ticket = desktop || process.env.DUPLIX_SIMULATION === '1' ? randomUUID() : ''
let revoked = false
const sockets = new Set()
let frame
function publish(state) {
  if (revoked) return
  revoked = !!state.revoked
  frame = 'data: ' + JSON.stringify(state) + '\n\n'
  for (const response of sockets) {
    if (revoked) response.end(frame)
    else if (!response.write(frame)) response.destroy()
  }
}
const native = ticket ? createNative(publish, desktop) : null
const act = native ? null : createAgent(publish)
const assets = {
  '/': ['index.html', 'text/html'],
  '/app.js': ['app.js', 'text/javascript'],
  '/display.js': ['display.js', 'text/javascript'],
  '/style.css': ['style.css', 'text/css'],
  '/sdk.js': ['node_modules/@evenrealities/even_hub_sdk/dist/index.js', 'text/javascript'],
}
const port = Number(process.env.PORT || 5187)
export let url = 'http://127.0.0.1:' + port
export const server = createServer(async (req, res) => {
  const fail = (code) => {
    res.writeHead(code)
    res.end()
  }
  if (
    req.headers.host !== '127.0.0.1:' + server.address().port ||
    (req.headers.origin && req.headers.origin !== url)
  )
    return fail(403)
  const path = req.url.split('?')[0]
  res.setHeader('Cache-Control', 'no-store')
  if (revoked && (path === '/events' || path === '/action')) return fail(403)
  if (native && (path === '/events' || path === '/action') &&
      new URL(req.url, url).searchParams.get('ticket') !== ticket) return fail(403)
  if (req.method === 'GET' && path === '/events') {
    if (sockets.size >= 16) return fail(429)
    res.writeHead(200, { 'Content-Type': 'text/event-stream' })
    if (frame) res.write(frame)
    sockets.add(res)
    res.on('close', () => sockets.delete(res))
    return
  }
  if (
    req.method === 'POST' &&
    path === '/action' &&
    req.headers['content-type'] === 'application/json'
  ) {
    try {
      let body = ''
      req.setEncoding('utf8')
      for await (const part of req) {
        body += part
        if (body.length > 2048) return fail(413)
      }
      const command = JSON.parse(body)
      const { action, value = '' } = command
      if (typeof value !== 'string' || value.length > 180) return fail(400)
      if (native) {
        const result = await native.command(command)
        if (result !== 200) return fail(result)
      } else act(action, value)
      res.end(frame)
    } catch {
      fail(400)
    }
    return
  }
  if (req.method !== 'GET' || !Object.hasOwn(assets, path)) return fail(404)
  try {
    const [file, type] = assets[path]
    const data = await readFile(new URL(file, import.meta.url))
    res.writeHead(200, { 'Content-Type': type + '; charset=utf-8' })
    res.end(data)
  } catch {
    fail(500)
  }
})
server.on('close', () => native?.close())
server.on('error', () => native?.close())
server.listen(port, '127.0.0.1', () => {
  url = 'http://127.0.0.1:' + server.address().port
  console.log('Duplix  ' + url)
})
