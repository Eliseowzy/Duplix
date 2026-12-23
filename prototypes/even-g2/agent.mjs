// All records and actions are fictional. Nothing is persisted or sent upstream.
const inbox = [
  {
    title: 'Duplix',
    label: 'PR #42 待审核',
    lines: ['修复语音中断后的重复提交', '新增 4 项回归测试，等待审核'],
    cause: '同一条指令被提交了两次',
    fix: '为每次提交分配唯一编号，过滤重复请求',
  },
  {
    title: 'Freefall',
    label: 'Issue #18 新反馈',
    lines: ['离线时无法打开最近的记录', '复现条件：断网后重新启动'],
    cause: '启动时没有读取本地缓存',
    fix: '先加载缓存，联网后再同步最新记录',
  },
  {
    title: 'MiniSkydive',
    label: 'CI 构建失败',
    lines: ['找不到模块 CoreMotion', 'FlightManager.swift · 第 24 行'],
    cause: '提交 a17c2e 引入了仅限 Apple 平台的依赖',
    fix: '用 canImport(CoreMotion) 保护平台代码，在 Linux 上运行替代测试',
  },
]
const emails = [
  { title: 'Alex', label: '设计确认', lines: ['请确认新版导航的设计。', '希望本周五交付。'] },
  {
    title: 'James',
    label: '明天的会议',
    lines: ['明天 10:30 讨论发布计划。', '请提前准备测试报告。'],
  },
  {
    title: 'GitHub',
    label: 'CI 构建失败',
    lines: inbox[2].lines,
    cause: inbox[2].cause,
    fix: inbox[2].fix,
  },
]
const home = ['帮我看看最近的 GitHub 消息', '整理最近一周的邮件', '记一下，明天体验 Duplix']
const idle = () => ({ kind: 'idle', hints: home })
const selection = (items, index) => items[index]
const nextHints = (item) =>
  item.fix
    ? ['哪次提交导致的？', '只生成修复方案', '记下来，明天处理']
    : ['记下来，明天处理', '返回列表', '查看备忘录']
export function createAgent(emit, schedule = setTimeout) {
  let screen = idle(),
    stack = [],
    notes = [],
    draft = '',
    revision = 0
  const publish = () => emit({ ...screen, draft })
  function show(page, push = false) {
    if (push) stack.push(screen)
    screen = page
    publish()
  }
  function notice(title, text, next = idle()) {
    const id = ++revision
    show({ kind: 'notice', title, text, hints: next.hints })
    schedule(() => {
      if (id === revision) show(next)
    }, 2500)
  }
  function read(source, filter = '') {
    const id = ++revision
    stack = []
    const mail = source === '邮件'
    const items = (mail ? emails : inbox).filter((item) => !filter || item.title === filter)
    const hints = [mail ? '只看 GitHub 的' : '只看 MiniSkydive', '停止']
    const title = filter ? source + ' / ' + filter : source
    const stage = (text) => show({ kind: 'running', source, title, text, hints })
    stage(filter ? '已调整范围，重新筛选' : '正在理解指令…')
    schedule(() => {
      if (id === revision) stage(mail ? '正在读取最近一周的邮件…' : '正在检查未读通知…')
    }, 650)
    schedule(() => {
      if (id === revision) stage('正在整理需要关注的消息…')
    }, 2350)
    schedule(() => {
      if (id !== revision) return
      show({
        kind: 'list',
        source,
        title,
        items,
        index: 0,
        hints: filter ? ['第一条', '显示全部'] : ['第三个', hints[0], '记下来，明天处理'],
      })
    }, 3700)
  }
  function detail(item) {
    show(
      {
        kind: 'detail',
        title: item.title,
        text: item.label,
        lines: item.lines,
        item,
        hints: nextHints(item),
      },
      true,
    )
  }
  function card(title, text, item, hints) {
    show({ kind: 'card', title, text, item, hints }, true)
  }
  function memo(text) {
    notes.unshift({ title: '备忘 ' + (notes.length + 1), label: text, lines: [] })
    stack = []
    notice('已记在本次会话', text, { ...idle(), hints: ['查看备忘录', ...home.slice(0, 2)] })
  }
  function respond(q) {
    const { kind, source, items, index } = screen
    const item = screen.item || items?.[index]
    if (/^(停|停止|取消|算了|stop|别做了)/i.test(q)) return act('stop')
    if (/^(返回|上一步|回到列表)/.test(q)) return act('back')
    if (/备忘录|记了什么|我的记录/.test(q) && !/^记/.test(q)) {
      stack = []
      return show(
        notes.length
          ? { kind: 'list', title: '本次备忘', items: notes.slice(0, 30), index: 0, hints: home }
          : {
              kind: 'card',
              title: '本次备忘',
              text: '还没有记录，试试输入「记一下，明天看 PR」。',
              hints: home,
            },
      )
    }
    if (/^(帮我)?(记一下|记下|记住|记录|提醒我|保存)/.test(q)) {
      const text = q.replace(/^(帮我)?(记一下|记下来|记下|记住|记录|提醒我|保存)[，,：: ]*/, '')
      const ref = screen.item
        ? screen.item.title + ' · ' + (screen.kind === 'card' ? screen.text : screen.item.label)
        : item?.label
      return memo(
        ref && (!text || /^(明天处理|稍后处理|这个)/.test(text))
          ? [ref, text].filter(Boolean).join('，')
          : text || '待处理事项',
      )
    }
    if (/只看|只要|筛选|只保留/.test(q) && source) {
      const filter = (source === '邮件' ? emails : inbox).find((x) =>
        q.toLowerCase().includes(x.title.toLowerCase()),
      )
      if (filter) return read(source, filter.title)
    }
    if (/全部/.test(q) && source) return read(source)
    if (/邮件|邮箱|mail/i.test(q)) return read('邮件')
    if (/github|通知|消息/i.test(q)) return read('GitHub')
    const ordinal = q.match(/第?([一二三123])(?:个|条|封|项)|^([123])$/)
    if (items && ordinal) {
      const i = '一二三123'.indexOf(ordinal[1] || ordinal[2]) % 3
      if (!items[i]) return notice('超出列表范围', '当前只有 ' + items.length + ' 条', screen)
      screen = { ...screen, index: i }
      return act('click')
    }
    if (/原因|为什么|哪次|提交|怎么回事|修|方案|解决/.test(q)) {
      if (!item?.fix) {
        return show(
          {
            kind: 'choice',
            title: '要查看哪个项目？',
            items: inbox,
            index: 2,
            pending: q,
            hints: ['第三个', '第一条', '返回'],
          },
          kind !== 'running',
        )
      }
      const fix = /修|方案|解决/.test(q)
      return card(
        item.title + (fix ? ' · 修复建议' : ' · 原因'),
        fix ? item.fix : item.cause,
        item,
        fix ? ['记下来，明天处理', '返回'] : ['只生成修复方案', '记下来，明天处理'],
      )
    }
    if (/^(打开|展开|查看|确定)/.test(q) && items) return act('click')
    if (/^第?三|构建|ci\b/i.test(q)) return detail(inbox[2])
    if (kind === 'running') return read(source)
    return card('模拟范围', '试试查看 GitHub、整理邮件或记一条备忘。', null, home)
  }
  function act(action, value = '') {
    if (action === 'draft') {
      draft = value
      publish()
      return
    }
    if (action === 'submit') {
      if (!value.trim()) return
      draft = ''
      revision++
      respond(value.trim())
      return
    }
    if (action === 'reset') {
      notes = []
      stack = []
      revision++
      draft = ''
      return show(idle())
    }
    if (action === 'stop' || (action === 'back' && screen.kind === 'running')) {
      draft = ''
      stack = []
      return notice('已停止', '本次任务已结束')
    }
    if (draft) {
      if (action === 'back') {
        draft = ''
        publish()
      }
      return
    }
    if (action === 'back') {
      revision++
      return show(stack.pop() || idle())
    }
    const { items, index, kind } = screen
    if (items && ['up', 'down'].includes(action)) {
      return show({
        ...screen,
        index: (index + (action === 'up' ? -1 : 1) + items.length) % items.length,
      })
    }
    if (action !== 'click') return
    if (kind === 'idle') return read('GitHub')
    if (kind === 'running') return
    if (!items) return act('back')
    const item = selection(items, index)
    if (kind === 'choice') {
      const query = screen.pending
      detail(item)
      return respond(query)
    }
    if (screen.title === '本次备忘')
      return card(item.title, item.label, null, ['返回', '查看备忘录'])
    detail(item)
  }
  publish()
  return act
}
