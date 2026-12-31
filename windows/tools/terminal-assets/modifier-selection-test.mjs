// The actual page callbacks run with a small xterm boundary. No browser, shell,
// package install or real conversation is needed for these recorded bytes.
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import vm from 'node:vm'

const messages = [], writes = [], terminalListeners = new Map(), windowListeners = new Map(), screenListeners = new Map()
let hostMessage, onKey, customKey, selection = '', passed = 0
const style = { setProperty() {} }
const element = { style, addEventListener: (name, callback) => terminalListeners.set(name, callback) }
const screen = { style, clientWidth: 900, clientHeight: 500, querySelector: () => null,
  addEventListener: (name, callback) => screenListeners.set(name, callback) }
const buffer = { viewportY: 12, baseY: 90 }
class Terminal {
  constructor() { this.cols = 80; this.rows = 24; this.options = {}; this.element = element; this.textarea = { addEventListener() {} } }
  loadAddon() {} open() {} onData() {} onTitleChange() {} onBell() {}
  onKey(callback) { onKey = callback }
  attachCustomKeyEventHandler(callback) { customKey = callback }
  getSelection() { return selection }
  hasSelection() { return selection.length > 0 }
  write(bytes, completed) { writes.push(bytes); selection = ''; completed?.() }
  get buffer() { return { active: buffer } }
}
const context = vm.createContext({
  Terminal, FitAddon: class {}, SearchAddon: class { onDidChangeResults() {} }, WebLinksAddon: class {}, WebglAddon: class {},
  document: { visibilityState: 'hidden', body: { style }, documentElement: { style }, getElementById: () => screen,
    fonts: { load: () => new Promise(() => {}) }, addEventListener() {} },
  window: { chrome: { webview: { postMessage: message => messages.push(message), addEventListener: (_, callback) => { hostMessage = callback } } },
    addEventListener: (name, callback) => windowListeners.set(name, callback), devicePixelRatio: 1 },
  getComputedStyle: () => ({ visibility: 'visible' }), matchMedia: () => ({ addEventListener() {} }),
  ResizeObserver: class { observe() {} }, IntersectionObserver: class { observe() {} },
  setTimeout: () => 1, clearTimeout() {}, requestAnimationFrame() {}
})
const source = (await readFile(new URL('terminal.js', import.meta.url), 'utf8')).replace(/^import .*$/gm, '')
vm.runInContext(source, context)
const test = (name, action) => { action(); passed++; console.log('PASS ' + name) }
const saved = 'SYNTHETIC earlier command\nchosen result stays readable'
const selectRecordedText = () => {
  terminalListeners.get('mousedown')({ button: 0 })
  selection = saved
  windowListeners.get('mouseup')({ button: 0 })
  hostMessage({ data: { type: 'data', data: '\x1b[2J\x1b[HSYNTHETIC replacement\r\nnew output replaced the live selection' } })
  assert.equal(selection, '')
}
const event = (key, type = 'keydown') => ({ type, key, code: key === 'Control' ? 'ControlLeft' : key === 'Shift' ? 'ShiftLeft' : 'KeyC',
  ctrlKey: true, shiftKey: key === 'Shift' || key === 'c', preventDefault() { this.prevented = true } })
const copy = () => { const key = event('c'); assert.equal(customKey(key), false); assert.equal(key.prevented, true); return messages.at(-1) }

selectRecordedText()
test('recorded output replaces the live selection once', () => {
  assert.equal(writes.join(''), '\x1b[2J\x1b[HSYNTHETIC replacement\r\nnew output replaced the live selection')
})
test('Control alone never enters xterm or changes the reading place', () => {
  for (const type of ['keydown', 'keyup']) {
    const key = event('Control', type)
    const held = vm.runInContext('holding', context)
    if (type === 'keydown') screenListeners.get('keydown')(key)
    assert.equal(customKey(key), false)
    assert.equal(vm.runInContext('holding', context), held)
    assert.equal(buffer.viewportY, 12)
  }
})
test('modifier callbacks retain the copied snapshot', () => {
  for (const key of ['Control', 'Shift', 'Alt', 'AltGraph', 'Meta']) onKey({ domEvent: event(key) })
  assert.equal(copy().text, saved)
})
test('Control Shift C copies the marked bytes after output erased xterms selection', () => {
  assert.equal(customKey(event('Control')), false)
  assert.equal(customKey(event('Shift')), false)
  const copied = copy()
  assert.equal(copied.type, 'copy')
  assert.equal(copied.text, saved)
  assert.equal(buffer.viewportY, 12)
})
test('a real typing key still clears the retained snapshot', () => {
  const typed = event('a'); typed.code = 'KeyA'; typed.ctrlKey = false; typed.shiftKey = false
  assert.equal(customKey(typed), true)
  onKey({ domEvent: typed })
  const copies = messages.filter(message => message.type === 'copy').length
  hostMessage({ data: { type: 'copy' } })
  assert.equal(messages.filter(message => message.type === 'copy').length, copies)
})
test('real reading gestures still release the temporary scroll hold', () => {
  const held = vm.runInContext('holding', context)
  screenListeners.get('wheel')({})
  screenListeners.get('keydown')(event('ArrowUp'))
  assert.equal(vm.runInContext('holding', context), held + 2)
})
console.log(`${passed} passed, 0 failed`)
