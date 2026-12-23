import { spawn } from 'node:child_process'
import { server, url, ticket } from './server.mjs'
import { fileURLToPath } from 'node:url'

server.once('listening', () => {
  const binary = fileURLToPath(new URL('./node_modules/.bin/evenhub-simulator', import.meta.url))
  const child = spawn(binary, [url + '/?g2' + (ticket ? '#' + ticket : ''), ...process.argv.slice(2)], { stdio: 'inherit' })
  child.on('error', (err) => {
    console.error(err.message)
    process.exit(1)
  })
  child.on('exit', (code) => process.exit(code ?? 0))
})
