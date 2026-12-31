// The real page chooses its redraw mode from xterm's public modes/buffer API.
// This tiny boundary renders only the ANSI bytes used by the synthetic frames.
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import vm from 'node:vm'

const source = (await readFile(new URL('terminal.js', import.meta.url), 'utf8')).replace(/^import .*$/gm, '')
const line = '─'.repeat(30)
const modern = ['SYNTHETIC conversation', line, '❯ first draft line', '  second draft line', line, '  esc to cancel']
const framed = ['SYNTHETIC earlier conversation', '╭' + line + '╮', '│ > old draft text              │', '╰' + line + '╯', '  esc to cancel']
const frame = (rows, cursor, focus = true) => '\x1b[2J\x1b[H' + (focus ? '\x1b[?1004h' : '\x1b[?1004l') + rows.join('\r\n') + `\x1b[${cursor + 1};5H`

function fixture() {
  const messages = [], writes = [], timers = new Map()
  let hostMessage, terminal, serial = 0
  const element = { style: { setProperty() {} }, addEventListener() {} }
  const screen = { ...element, clientWidth: 900, clientHeight: 500, querySelector: () => null }
  class Terminal {
    constructor() { terminal = this; this.cols = 80; this.rows = 24; this.options = {}; this.element = element; this.textarea = element; this.resets = 0; this.resetState() }
    resetState() { this.lines = Array.from({ length: this.rows }, () => ''); this.x = this.y = 0; this.focusMode = false }
    reset() { this.resets++; this.resetState() }
    loadAddon() {} open() {} onData() {} onTitleChange() {} onBell() {} onKey() {} attachCustomKeyEventHandler() {}
    resize(cols, rows) { this.cols = cols; this.rows = rows; this.lines.length = rows; for (let i = 0; i < rows; i++) this.lines[i] ??= '' }
    scrollToBottom() {} scrollToLine() {} getSelection() { return '' }
    get modes() { return { sendFocusMode: this.focusMode } }
    get buffer() { return { active: { baseY: 0, viewportY: 0, cursorY: this.y, cursorX: this.x, length: this.lines.length,
      getLine: at => this.lines[at] === undefined ? undefined : { translateToString: () => this.lines[at] } } } }
    write(bytes, completed) {
      writes.push(bytes)
      for (const token of bytes.match(/\x1b\[[?0-9;]*[A-Za-z]|\x1bc|\r|\n|[^\x1b\r\n]+/g) || []) {
        if (token === '\x1bc') this.resetState()
        else if (token === '\x1b[2J') this.lines.fill('')
        else if (token === '\x1b[?1004h') this.focusMode = true
        else if (token === '\x1b[?1004l') this.focusMode = false
        else if (token.startsWith('\x1b[') && token.endsWith('H')) {
          const [row = 1, col = 1] = token.slice(2, -1).split(';').map(value => Number(value) || 1); this.y = row - 1; this.x = col - 1
        } else if (token === '\r') this.x = 0
        else if (token === '\n') this.y = Math.min(this.rows - 1, this.y + 1)
        else if (!token.startsWith('\x1b')) {
          const cells = Array.from(this.lines[this.y].padEnd(this.x, ' ')); cells.splice(this.x, Array.from(token).length, ...Array.from(token)); this.lines[this.y] = cells.join(''); this.x += Array.from(token).length
        }
      }
      completed?.()
    }
  }
  const context = vm.createContext({
    Terminal, FitAddon: class { proposeDimensions() { return { cols: 60, rows: 18 } } }, SearchAddon: class { onDidChangeResults() {} }, WebLinksAddon: class {}, WebglAddon: class {},
    document: { visibilityState: 'hidden', body: element, documentElement: element, getElementById: () => screen, fonts: { load: () => new Promise(() => {}) }, addEventListener() {} },
    window: { chrome: { webview: { postMessage: message => messages.push(message), addEventListener: (_, callback) => { hostMessage = callback } } }, addEventListener() {}, devicePixelRatio: 1 },
    getComputedStyle: () => ({ visibility: 'visible' }), matchMedia: () => ({ addEventListener() {} }), ResizeObserver: class { observe() {} }, IntersectionObserver: class { observe() {} },
    setTimeout: (callback, ms) => { const id = ++serial; timers.set(id, { callback, ms }); return id }, clearTimeout: id => timers.delete(id), requestAnimationFrame() {}
  })
  vm.runInContext(source, context)
  return { terminal, writes, timers, messages, read: expression => vm.runInContext(expression, context),
    feed: bytes => hostMessage({ data: { type: 'data', data: bytes } }),
    post: message => hostMessage({ data: message }), ask: () => vm.runInContext('ask({ cols: 60, rows: 18 })', context) }
}
let passed = 0
const test = (name, action) => { action(); passed++; console.log('PASS ' + name) }
const immediate = fixture => { fixture.ask(); assert.equal(fixture.terminal.cols, 60); assert.equal(fixture.read('asked'), null) }
test('a prompt with focus reporting off is a normal shell size', () => {
  const f = fixture(); f.feed(frame(modern, 3, false)); immediate(f)
})
test('focus reporting alone never identifies PowerShell as Claude', () => {
  const f = fixture(); f.feed(frame(['PS C:\\synthetic> echo ready', 'ready', 'PS C:\\synthetic>'], 2)); immediate(f)
})
test('a Claude prompt elsewhere does not match a cursor outside its text box', () => {
  const f = fixture(); f.feed(frame(modern, 0)); immediate(f)
})
test('a multiline Claude draft keeps the old grid until its whole redraw arrives', () => {
  const f = fixture(); const recorded = frame(modern, 3); f.feed(recorded); f.ask()
  assert.equal(f.terminal.cols, 80); assert.equal(f.terminal.rows, 24); assert.equal(f.terminal.resets, 0)
  assert.equal(f.read('asked.mode'), 'screen'); assert.equal([...f.timers.values()].at(-1).ms, 1500)
  assert.equal(f.writes.filter(bytes => bytes === recorded).length, 1)
  const during = ' SYNTHETIC text printed while the size changes'; f.feed(during)
  assert.equal(f.terminal.cols, 80); assert.equal(f.writes.filter(bytes => bytes === during).length, 1)
  const replacement = '\x1bc' + frame(modern, 3)
  f.post({ type: 'replay', redrawn: true, cols: 60, rows: 18, data: replacement })
  assert.equal(f.terminal.cols, 60); assert.equal(f.terminal.rows, 18); assert.equal(f.terminal.resets, 1)
  assert.equal(f.writes.filter(bytes => bytes === replacement).length, 1)
  assert.equal(f.read('asked'), null); assert.equal(f.timers.size, 0)
})
test('the older framed Claude prompt uses the same finished-screen wait', () => {
  const f = fixture(); f.feed(frame(framed, 2)); f.ask()
  assert.equal(f.read('asked.mode'), 'screen'); assert.equal(f.terminal.cols, 80)
})
test('leaving Claude returns the next resize to normal shell sizing', () => {
  const f = fixture(); f.feed(frame(modern, 3)); f.ask(); assert.equal(f.read('asked.mode'), 'screen')
  f.feed(frame(['SYNTHETIC Claude exited', 'PS C:\\synthetic>'], 1, false)); immediate(f)
  assert.equal(f.read('sizing'), 'now')
})
test('ordinary Codex and Gemini prompts remain immediate', () => {
  for (const prompt of ['› Summarize the changes', '> Type your message']) {
    const f = fixture(); f.feed(frame(['SYNTHETIC CLI', line, prompt, line], 2)); immediate(f)
  }
})
test('an older framed table is not a Claude draft', () => {
  const f = fixture(); f.feed(frame(['│ label │ value │', '╭' + line + '╮', '│ > shown output │ value │', '╰' + line + '╯'], 2)); immediate(f)
})
console.log(`${passed} passed, 0 failed`)
