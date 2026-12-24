import { strict as assert } from 'node:assert'
import { execFile } from 'node:child_process'
import { promisify } from 'node:util'
import { writeFile } from 'node:fs/promises'
import { listen } from './recipient.mjs'

const [, , directory, countArg = '120', candidate] = process.argv
assert.match(candidate, /^[0-9a-f]{7,40}$/)
const count = Number(countArg)
assert.ok(Number.isInteger(count) && count > 0 && count <= 120)

const paths = {
  qwen: ['socketJSON', 'socketString'],
  gemini: ['message', 'socketJSON', 'socketString'],
  openai: ['dataURI', 'message', 'envelope', 'socketJSON', 'socketString'],
  chat: ['dataURI', 'message', 'httpJSON', 'httpBody'],
  responses: ['dataURI', 'message', 'httpJSON', 'httpBody'],
}
const live = mode => paths[mode].includes('socketJSON')
const common = ['hostTransfer', 'swiftBase64', 'swiftJSON', 'ffiInput', 'rustParse',
  'rustSerialize', 'rustBox', 'swiftReply', 'swiftParse']
const required = (mode, medium) => medium === 'audio'
  ? [...common, 'pcm16', 'sampleData', 'sampleAppend', 'rustDecode', 'audioBase64', 'audioEvent',
    'socketJSON', 'socketString']
  : [...common, 'raster', 'jpeg', 'imageEvent', ...paths[mode]]
const chunks = ['audioBase64', 'audioEvent', 'swiftParse', 'socketJSON', 'socketString']

function summarize(lines, mode, medium) {
  const stages = {}
  let operations = 0, copies = 0, conversions = 0
  for (const [source, kind, name] of lines) {
    if (source !== medium) continue
    assert.ok(['share', 'copy', 'convert', 'copyChunk', 'convertChunk'].includes(kind))
    const stage = stages[name] ??= { kind, n: 0 }
    assert.equal(kind, stage.kind)
    stage.n++
    if (kind.startsWith('copy')) {
      operations++
      if (stage.n === 1) copies++
    }
    if (kind.startsWith('convert') && stage.n === 1) conversions++
  }
  assert.deepEqual(Object.keys(stages).sort(), required(mode, medium).sort())
  for (const [name, stage] of Object.entries(stages)) {
    const split = medium === 'audio' && chunks.includes(name)
    assert.equal(stage.n, split ? 3 : 1, name)
    assert.equal(stage.kind.endsWith('Chunk'), split)
  }
  return { operations, copies, conversions, stages }
}

function analyze(stderr, received, mode, n) {
  const lines = stderr.split('\n').filter(s => s.startsWith('TRACE ')).map(s => s.slice(6).split(' '))
  const frames = []
  assert.equal(received.length, n, 'unexpected number of deliveries')
  for (let index = 0; index < n; index++) {
    assert.deepEqual(lines.shift(), ['begin', String(index)])
    const end = lines.findIndex(parts => parts[0] === 'end')
    assert.ok(end > 0)
    const stages = lines.splice(0, end)
    assert.deepEqual(lines.shift(), ['end', String(index), ...received[index]], 'wrong recipient bytes')
    const picture = summarize(stages, mode, 'image')
    const sound = live(mode) ? summarize(stages, mode, 'audio') : null
    const other = stages.filter(([medium]) => medium !== 'image' && !(sound && medium === 'audio'))
    assert.deepEqual(other, [['bridge', 'free', 'reply']])
    frames.push({ picture, sound })
  }
  assert.equal(lines.length, 0)
  assert.equal(new Set(received.map(row => row[0])).size, n)
  if (live(mode)) assert.equal(new Set(received.map(row => row[1])).size, n)
  return frames
}

async function measure(mode, version, n, extra = []) {
  const endpoint = await listen(mode)
  try {
    const executable = directory + '/' + version + '/probe'
    const { stderr } = await promisify(execFile)(executable, [String(endpoint.port), mode, String(n), ...extra],
      { timeout: 90000, maxBuffer: 4000000 })
    const records = analyze(stderr, endpoint.seen, mode, n)
    assert.throws(() => analyze(stderr, endpoint.seen.concat(endpoint.seen[0]), mode, n), /deliveries/)
    const wrong = structuredClone(endpoint.seen)
    wrong[0][0] = 'different'
    assert.throws(() => analyze(stderr, wrong, mode, n), /recipient bytes/)
    assert.throws(() => analyze(stderr.replace('TRACE image copy swiftReply\n', ''), endpoint.seen, mode, n))
    const patterns = [], rows = []
    for (const [i, record] of records.entries()) {
      let pattern = patterns.findIndex(x => JSON.stringify(x) === JSON.stringify(record))
      if (pattern < 0) pattern = patterns.push(record) - 1
      const [jpegSHA256, audioSHA256, bytes] = endpoint.seen[i]
      rows.push({ pattern, jpegSHA256, audioSHA256, bytes: Number(bytes) })
    }
    return { version, mode, patterns, rows }
  } finally { endpoint.close() }
}

const result = { count, groups: [] }
for (const mode of Object.keys(paths)) {
  const base = await measure(mode, '85a4653', count)
  const current = await measure(mode, candidate, count)
  for (const group of [base, current]) {
    for (const [idx, { picture, sound }] of group.patterns.entries()) {
      const n = group.rows.filter(row => row.pattern === idx).length
      console.log(mode, group.version, 'n=' + n, 'image copies', picture.copies, 'conversions', picture.conversions,
        ...(sound ? ['audio copies', sound.copies, 'operations', sound.operations, 'conversions', sound.conversions] : []))
    }
    result.groups.push(group)
  }
  assert.deepEqual(current.rows, base.rows, mode + ' payloads or stage patterns differ')
  assert.deepEqual(current.patterns, base.patterns, mode + ' copy counts changed')
  if (mode === 'qwen') {
    const forced = await measure(mode, current.version, 1, ['force-copy'])
    const p = forced.patterns[0].picture
    assert.equal(p.stages.hostTransfer.kind, 'copy')
    assert.equal(p.copies, current.patterns[0].picture.copies + 1)
    assert.equal(forced.rows[0].jpegSHA256, current.rows[0].jpegSHA256)
    result.control = p
    console.log('PASS detected forced JPEG copy and unchanged content')
  }
}
await writeFile(directory + '/pipeline.json', JSON.stringify(result, null, 2) + '\n')
console.log('PASS per-frame delivery, stage counts, baseline parity and negative controls')
