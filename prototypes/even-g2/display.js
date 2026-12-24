// Use the WebView's CJK fonts. Send the same 576×288 canvas in four G2 image regions.
export function draw(canvas, s) {
  const ctx = canvas.getContext('2d')
  const ink = (v) => (ctx.fillStyle = 'rgb(' + [v, v, v] + ')')
  function rect(x, y, w, h, r, v) {
    ink(v)
    ctx.beginPath()
    ctx.roundRect(x, y, w, h, r)
    ctx.fill()
  }
  function font(size, weight = 500) {
    ctx.font = weight + ' ' + size + 'px -apple-system,"PingFang SC",sans-serif'
  }
  function write(str, x, y, size = 24, v = 255, w = 540 - x, weight = 500) {
    font(size, weight)
    const chars = Array.from(str)
    if (ctx.measureText(str).width > w) {
      while (chars.length && ctx.measureText(chars.join('') + '…').width > w) chars.pop()
      str = chars.join('') + '…'
    }
    ink(v)
    ctx.fillText(str, x, y)
  }
  function wrap(str, size) {
    font(size)
    const result = []
    let line = ''
    for (const ch of str) {
      if (ctx.measureText(line + ch).width > 507 || ch === '\n') {
        result.push(line)
        line = ''
      }
      if (ch !== '\n') line += ch
    }
    result.push(line)
    return result
  }
  function lines(str, y, size, count, tail = false) {
    const result = wrap(str, size)
    const visible = tail ? result.slice(-count) : result.slice(0, count)
    if (!tail && result.length > count) visible[count - 1] += '…'
    visible.forEach((t, i) => write(t, 32, y + i * (size + 10), size))
  }
  function head(t) {
    rect(32, 27, 7, 22, 3, 255)
    write(t, 54, 47, 25, 220, 415, 600)
    rect(32, 67, 512, 2, 0, 92)
  }
  const foot = (t) => write(t, 32, 267, 19, 170)
  rect(0, 0, 576, 288, 0, 0)
  if (s.kind === 'idle' && !s.draft) {
    head('Duplix')
    lines('等待指令', 147, 30, 2)
    foot('请在输入框中提交任务')
  } else if (s.draft) {
    write('正在输入', 32, 119, 21, 180)
    lines(s.draft + '▏', 163, 28, 3, true)
  } else if (s.kind === 'list' || s.kind === 'choice') {
    head(s.title)
    write(s.index + 1 + ' / ' + s.items.length, 462, 46, 20, 185, 105)
    const start = Math.max(0, Math.min(s.index - 1, s.items.length - 3))
    s.items.slice(start, start + 3).forEach((item, i) => {
      const y = 79 + i * 52,
        selected = s.index === start + i
      if (selected) rect(27, y, 522, 49, 10, 240)
      write(item.title, 43, y + 33, 24, selected ? 0 : 250, 194, 600)
      write(item.label, 249, y + 33, 23, selected ? 0 : 205, 287)
    })
    foot('上下滑动选择     单击打开     双击返回')
  } else if (s.kind === 'detail') {
    const all = wrap([s.text, ...(s.lines || [])].join('\n'), 26)
    const pages = Math.max(1, Math.ceil(all.length / 4))
    s.page = Math.max(0, Math.min(s.page || 0, pages - 1))
    head(s.title)
    if (pages > 1) write(s.page + 1 + ' / ' + pages, 462, 46, 20, 185, 105)
    all.slice(s.page * 4, s.page * 4 + 4).forEach((t, i) => write(t, 32, 112 + i * 36, 26, 255))
    foot(pages > 1 ? '上下滑动翻页     单击返回' : s.session ? '单击返回结果列表' : '输入追问，或单击返回')
  } else if (s.kind === 'card') {
    head(s.title)
    lines(s.text, 114, 26, 4)
    foot('单击返回')
  } else if (s.kind === 'running' || s.kind === 'notice') {
    write(s.title, 32, 144, 24, 190)
    lines(s.text, 189, 26, 2)
    if (s.kind === 'running' && !s.stopping) foot(s.session && !s.question ? '长按停止' : '可继续输入要求，长按停止')
  }
}
export async function connect(canvas, send) {
  const sdk = await import('/sdk.js')
  const bridge = await sdk.waitForEvenAppBridge()
  const images = Array.from({ length: 4 }, (_, i) => ({
    containerID: i + 2,
    containerName: 'tile' + i,
    width: 288,
    height: 144,
    xPosition: (i % 2) * 288,
    yPosition: Math.floor(i / 2) * 144,
    zOrderIndex: i + 2,
  }))
  const page = {
    containerTotalNum: 5,
    imageObject: images,
    textObject: [
      {
        containerID: 1,
        containerName: 'touch',
        content: ' ',
        width: 576,
        height: 288,
        xPosition: 0,
        yPosition: 0,
        isEventCapture: 1,
        zOrderIndex: 1,
      },
    ],
  }
  const result = await bridge.createStartUpPageContainer(page)
  if (result !== sdk.StartUpPageCreateResult.success) throw Error('G2 startup ' + result)
  bridge.onEvenHubEvent((e) => {
    const input = e.textEvent || e.sysEvent
    if (!input) return
    const action = { 0: 'click', 1: 'up', 2: 'down', 3: 'back', 9: 'stop' }[input.eventType ?? 0]
    if (action) send(action)
  })
  const tile = document.createElement('canvas')
  tile.width = 288
  tile.height = 144
  const context = tile.getContext('2d')
  const last = []
  let busy = false,
    dirty = false
  return async function flush() {
    dirty = true
    if (busy) return
    busy = true
    try {
      while (dirty) {
        dirty = false
        for (const img of images) {
          context.drawImage(canvas, -img.xPosition, -img.yPosition)
          const data = tile.toDataURL('image/png').split(',')[1]
          if (last[img.containerID] === data) continue
          const status = await bridge.updateImageRawData({
            containerID: img.containerID,
            containerName: img.containerName,
            imageData: data,
          })
          if (status !== sdk.ImageRawDataUpdateResult.success) throw Error('G2 image ' + status)
          last[img.containerID] = data
        }
      }
    } finally {
      busy = false
    }
  }
}
