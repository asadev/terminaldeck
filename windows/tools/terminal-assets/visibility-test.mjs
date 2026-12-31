// Exercise the actual page event/lifetime code without a shell or real account.
// The synthetic recorded bytes must flow once while fitting/painting is hidden.
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import vm from 'node:vm'

const listeners = new Map(), messages = [], writes = [], timers = new Map()
let resizeObserver, intersectionObserver, hostMessage, rendererLoads = 0, refreshes = 0, measurements = 0, nextTimer = 0
const element = { addEventListener() {}, classList: { add() {}, remove() {} }, style: { setProperty() {} } }
const screen = { ...element, clientWidth: 900, clientHeight: 500, querySelector: () => null }
const document = {
  visibilityState: 'hidden', body: element, documentElement: element,
  getElementById: () => screen,
  fonts: { load: () => new Promise(() => {}) },
  addEventListener: (name, callback) => listeners.set(name, callback)
}
class Terminal {
  constructor() { this.cols = 80; this.rows = 24; this.options = {}; this.element = element; this.textarea = element }
  loadAddon(addon) { if (addon instanceof WebglAddon) rendererLoads++ }
  open() {}
  onData() {} onTitleChange() {} onBell() {} onKey() {} attachCustomKeyEventHandler() {}
  write(bytes, completed) { writes.push(bytes); completed?.() }
  refresh() { refreshes++ }
  resize(cols, rows) { this.cols = cols; this.rows = rows }
  get buffer() { return { active: { viewportY: 0, baseY: 0 } } }
  scrollToBottom() {}
}
class WebglAddon { onContextLoss() {} }
const context = vm.createContext({
  Terminal, WebglAddon, SearchAddon: class { onDidChangeResults() {} }, WebLinksAddon: class {},
  FitAddon: class { proposeDimensions() { measurements++; return { cols: 100, rows: 30 } } },
  document, window: { chrome: { webview: { postMessage: message => messages.push(message), addEventListener: (_, callback) => { hostMessage = callback } } }, addEventListener() {}, devicePixelRatio: 1 },
  getComputedStyle: () => ({ visibility: 'visible' }),
  matchMedia: () => ({ addEventListener() {} }),
  ResizeObserver: class { constructor(callback) { resizeObserver = callback } observe() {} },
  IntersectionObserver: class { constructor(callback) { intersectionObserver = callback } observe() {} },
  requestAnimationFrame: callback => callback(),
  setTimeout: callback => { const id = ++nextTimer; timers.set(id, callback); return id },
  clearTimeout: id => timers.delete(id)
})
const source = (await readFile(new URL('terminal.js', import.meta.url), 'utf8')).replace(/^import .*$/gm, '')
vm.runInContext(source, context)
const bytes = '\x1b[32mSYNTHETIC HEADER\x1b[0m\r\nprinted while hidden\r\nsecond recorded line'
hostMessage({ data: { type: 'data', data: bytes } })
resizeObserver(); resizeObserver(); intersectionObserver([{ isIntersecting: false }])
assert.equal(measurements, 0)
assert.equal(rendererLoads, 0)
assert.equal(refreshes, 0)
assert.equal(messages.filter(message => message.type === 'resize').length, 0)
assert.equal(writes.join(''), bytes, 'hidden output is retained once')

document.visibilityState = 'visible'; listeners.get('visibilitychange')()
for (const callback of [...timers.values()]) callback()
assert.equal(rendererLoads, 1)
assert.equal(messages.filter(message => message.type === 'resize').length, 1, 'return requests only the current size')
assert.equal(writes.join(''), bytes, 'return does not replay or double retained output')
const painted = refreshes, measured = measurements
document.visibilityState = 'hidden'; listeners.get('visibilitychange')()
resizeObserver(); intersectionObserver([{ isIntersecting: true }])
assert.equal(refreshes, painted)
assert.equal(measurements, measured)
hostMessage({ data: { type: 'data', data: '\r\nprinted in the same second as hiding' } })
assert.equal(writes.join(''), bytes + '\r\nprinted in the same second as hiding')
console.log('PASS terminal hidden work pauses, resumes once, and retains recorded output bytes')
