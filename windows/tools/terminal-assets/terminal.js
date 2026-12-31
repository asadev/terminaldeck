import { Terminal } from '@xterm/xterm'
import { FitAddon } from '@xterm/addon-fit'
import { SearchAddon } from '@xterm/addon-search'
import { WebLinksAddon } from '@xterm/addon-web-links'
import { WebglAddon } from '@xterm/addon-webgl'
import '@xterm/xterm/css/xterm.css'
import './terminal.css'

// Bundled so Windows 10 (no Cascadia installed) gets the same face as Windows 11.
// The variable font carries real intermediate weights, so 'a little heavier'
// is a true Medium instead of a synthesized or ignored weight.
const fontFamily = "'Deck Cascadia Mono', 'Cascadia Mono', Consolas, monospace"
const fontWeight = 500
const fontWeightBold = 700

const palettes = {
  dark: ['#191919', '#ededed', '#3b8fee', '#3b8fee29', '#2e3436', '#cc0000', '#4e9a06', '#c4a000', '#3465a4', '#75507b', '#06989a', '#d3d7cf', '#555753', '#ef2929', '#8ae234', '#fce94f', '#729fcf', '#ad7fa8', '#34e2e2', '#eeeeec'],
  light: ['#e8e8e8', '#141414', '#1a66c4', '#1a66c41a', '#2e3436', '#cc0000', '#3b7405', '#7c6500', '#3465a4', '#75507b', '#057375', '#d3d7cf', '#555753', '#951a1a', '#335413', '#534d1a', '#384e65', '#5d445b', '#135454', '#eeeeec']
}
const names = ['black', 'red', 'green', 'yellow', 'blue', 'magenta', 'cyan', 'white', 'brightBlack', 'brightRed', 'brightGreen', 'brightYellow', 'brightBlue', 'brightMagenta', 'brightCyan', 'brightWhite']
function setTheme(mode, surface = {}) {
  const p = palettes[mode] || palettes.dark
  const theme = { background: p[0], foreground: p[1], cursor: p[2], cursorAccent: p[0], selectionBackground: p[3] }
  names.forEach((name, i) => { theme[name] = p[i + 4] })
  for (const key of ['background', 'foreground']) {
    if (typeof surface[key] === 'string' && /^#[0-9a-f]{6}$/i.test(surface[key])) theme[key] = surface[key]
  }
  theme.cursorAccent = theme.background
  term.options.theme = theme
  document.body.style.backgroundColor = theme.background
  document.documentElement.style.colorScheme = mode

  document.documentElement.style.setProperty('--terminal-background', theme.background)
}
function send(message) { window.chrome?.webview?.postMessage(message) }
// allowTransparency gives the WebGL glyph atlas an alpha channel. On an opaque
// atlas Chromium draws ClearType (sub-pixel) text, which shows colour fringes
// and hard hinted edges next to the grayscale-smoothed WinUI text around it;
// with alpha it draws grayscale antialiasing like the rest of the app and the
// Mac. The page background is the same colour, so nothing else changes.
const term = new Terminal({ fontFamily, fontWeight, fontWeightBold, fontSize: 13, scrollback: 10000, allowProposedApi: true, allowTransparency: true })
const fit = new FitAddon()
const search = new SearchAddon()
term.loadAddon(fit)
term.loadAddon(search)
term.loadAddon(new WebLinksAddon((_event, uri) => send({ type: 'link', uri })))
// xterm's fit reads its parent's height without subtracting the parent's own
// padding, so the padded card must not be that parent: #screen is the exact
// content box and every fitted row is fully visible.
const screen = document.getElementById('screen')
term.open(screen)
// Mac-style overlay scroll bar: invisible until the terminal scrolls, then a thin
// rounded thumb that fades out again (no permanent Windows bar).
{
  const viewport = screen.querySelector('.xterm-viewport')
  let hide = 0
  const show = () => { viewport?.classList.add('td-scrolling'); clearTimeout(hide); hide = setTimeout(() => viewport?.classList.remove('td-scrolling'), 900) }
  viewport?.addEventListener('scroll', show, { passive: true })
}
setTheme('dark')
// Losing the GPU context (screen sleep, lock, idle GPU power saving) used to
// drop the terminal onto the DOM renderer for good. That renderer measures
// cells differently at 125/150% scaling, so the cursor drew a cell away from
// where typing landed. Reattach WebGL instead and redraw at the same cell size.
let webgl = null
const terminalVisible = () => document.visibilityState === 'visible' && screen.clientWidth > 0 && screen.clientHeight > 0 && getComputedStyle(screen).visibility !== 'hidden'
function attachWebgl() {
  if (webgl || !terminalVisible()) return
  try {
    const addon = new WebglAddon()
    addon.onContextLoss(() => { addon.dispose(); if (webgl === addon) webgl = null; setTimeout(recoverRenderer, 250) })
    term.loadAddon(addon)
    webgl = addon
  } catch (_) { webgl = null /* The DOM renderer is a supported fallback when WebGL is unavailable. */ }
}
function recoverRenderer() {
  if (!terminalVisible()) return
  attachWebgl()
  scheduleFit()
  term.refresh(0, term.rows - 1)
}
attachWebgl()
// xterm caches the cell size from the first measure. Once the bundled face has
// loaded, change to an equivalent family string so it measures the real face.
let currentAppearance = null
document.fonts.load(`${fontWeight} 13px 'Deck Cascadia Mono'`).then(() => {
  term.options.fontFamily = currentAppearance?.fontFamily?.trim() || `${fontFamily}, monospace`
  scheduleFit()
}, () => { })
document.addEventListener('visibilitychange', () => {
  if (terminalVisible()) recoverRenderer()
  else clearTimeout(settle)
})
term.onData(data => send({ type: 'input', data }))
term.onTitleChange(title => send({ type: 'title', title }))
term.onBell(() => send({ type: 'bell' }))
// Copy gives what was highlighted, not what the program has printed over it since,
// and also after xterm dropped the highlight itself (full-screen view, reset, mouse
// reports). The text is taken when the button is released or a search selects a
// match, and forgotten when the person clicks, selects again, types or pastes.
let highlighted = ''
let pressed = false
const forgetHighlighted = () => { highlighted = '' }
const selectedText = () => highlighted || term.getSelection()
const modifierOnly = event => ['Alt', 'AltGraph', 'Control', 'Meta', 'Shift'].includes(event.key)
term.element.addEventListener('mousedown', event => { if (event.button === 0) { pressed = true; forgetHighlighted() } }, true)
window.addEventListener('mouseup', event => { if (event.button === 0 && pressed) { pressed = false; highlighted = term.getSelection() } }, true)
term.onKey(({ domEvent }) => { if (!modifierOnly(domEvent)) forgetHighlighted() })
for (const name of ['input', 'paste']) term.textarea.addEventListener(name, forgetHighlighted)
term.attachCustomKeyEventHandler(event => {
  // A modifier begins a shortcut; it does not type or leave the reading place.
  // Keep it out of xterm's ordinary key path, including its key-up handling.
  if (modifierOnly(event)) return false
  if (event.type === 'keydown' && event.ctrlKey && event.shiftKey && event.code === 'KeyC' && selectedText()) {
    event.preventDefault()
    send({ type: 'copy', text: selectedText() })
    return false
  }
  if (event.type === 'keydown' && event.ctrlKey && event.code === 'KeyV') { event.preventDefault(); send({ type: 'pasteRequest' }); return false }
  if (event.type === 'keydown' && event.ctrlKey && event.code === 'KeyF') { event.preventDefault(); send({ type: 'findRequest' }); return false }
  if (event.type === 'keydown' && event.ctrlKey && event.code === 'KeyG') { event.preventDefault(); send({ type: 'findNext', previous: event.shiftKey }); return false }
  return true
})
let copyOnSelect = false
term.element.addEventListener('pointerup', event => {
  if (event.button === 0 && copyOnSelect && term.hasSelection()) send({ type: 'copy', text: term.getSelection() })
})
term.element.addEventListener('contextmenu', event => { event.preventDefault(); send({ type: 'contextMenu' }) })
search.onDidChangeResults(result => send({ type: 'findResult', index: result.resultIndex, count: result.resultCount }))
// The size of the terminal (24 Dec). Nothing changes while the box moves (a panel sliding in, a window being dragged):
// the old picture stands, and SETTLE ms after the last change the session is asked for ONE size. Who may change the
// terminal's own size then depends on the session (the host says which, `sizing`):
//   now     the terminal takes it at once; the program prints for it from then on
//   screen  the session answers with a whole finished screen (`replay`), or with the size alone (`size`)
//   answer  a session of another computer: its next output is for the new size
const SETTLE = 150, SCREEN_WAIT = 1500, ANSWER_WAIT = 700
let sizing = 'now'
let settle = 0
let fitted = false
let asked = null // { cols, rows, timer, output } while the session has not answered.
let replaying = false
let moved = false
let replayGeneration = 0
let replayPending = []
const clamp = (value, least, most) => Math.max(least, Math.min(most, value))
// The size the box has room for, within what a session can have.
function room() {
  if (!screen.clientWidth || !screen.clientHeight) return null
  const size = fit.proposeDimensions()
  return size && Number.isFinite(size.cols) && Number.isFinite(size.rows) ? { cols: clamp(size.cols, 20, 500), rows: clamp(size.rows, 5, 200) } : null
}
function scheduleFit() {
  clearTimeout(settle)
  if (!terminalVisible()) return
  if (fitted) settle = setTimeout(applyFit, SETTLE)
  else requestAnimationFrame(() => { if (!fitted) applyFit() })
}
function applyFit() {
  if (!terminalVisible()) return
  if (replaying) { moved = true; return } // It looks at the box when it is done.
  const size = room()
  if (!size) return
  fitted = true
  const known = asked || term
  if (size.cols !== known.cols || size.rows !== known.rows) ask(size)
}
function resize(cols, rows) {
  const end = atEnd()
  term.resize(cols, rows)
  if (end) term.scrollToBottom()
}
// Claude started inside a shell (including ssh) asks for focus reports and
// leaves the cursor inside its ruled text box. Match the session host's rule;
// focus mode or a prompt elsewhere in the conversation is not enough.
function claudeInTerminal() {
  if (term.modes?.sendFocusMode !== true) return false
  const buffer = term.buffer.active, first = Math.max(0, buffer.baseY - 40)
  const rows = []
  for (let row = first; row < Math.min(buffer.length, buffer.baseY + term.rows); row++) {
    const text = buffer.getLine(row)?.translateToString(true) || ''
    const letters = text.replace(/[\s\u2500-\u259f]/g, '')
    const upright = (text.match(/│/g) || []).length
    rows.push({ letters, ruled: (text.match(/─/g) || []).length >= 10 && !upright && !letters, barred: upright > 1, blank: !text.trim() })
  }
  let end = rows.length - 1
  while (end >= 0 && !rows[end].letters) end--
  const typing = row => rows[row]?.letters.startsWith('❯') || rows[row]?.letters.startsWith('>') && rows[row].barred && !(row > 1 && rows[row - 2].barred)
  const draft = before => {
    let last = -1, second = -1
    for (let row = Math.max(0, before - 40); row < before; row++) {
      if (rows[row].ruled && !(row > 0 && rows[row - 1].ruled)) { second = last; last = row }
    }
    if (second < 0 || last + 8 <= end) return null
    let prompt = second + 1
    while (prompt < rows.length && rows[prompt].ruled) prompt++
    if (!typing(prompt)) return null
    const bottom = rows.findIndex((row, at) => at > second && row.ruled)
    return bottom >= 0 ? { from: second + 1, to: bottom } : null
  }
  let box = draft(rows.length)
  if (!box) {
    let written = rows.length - 1
    while (written >= 0 && rows[written].blank) written--
    box = draft(written + 1)
  }
  const cursor = buffer.baseY + buffer.cursorY - first
  return box !== null && cursor >= box.from && cursor < box.to
}
function ask({ cols, rows }) {
  const output = asked?.output || []
  if (asked) clearTimeout(asked.timer)
  const mode = sizing === 'now' && claudeInTerminal() ? 'screen' : sizing
  if (mode === 'now') { asked = null; resize(cols, rows); if (output.length) term.write(output.join('')) }
  // Whatever happens, the terminal has its new size soon.
  else asked = { cols, rows, output, mode, timer: setTimeout(answered, mode === 'screen' ? SCREEN_WAIT : ANSWER_WAIT) }
  send({ type: 'resize', cols, rows })
}
// The size asked for is the session's now. In one go with what follows, so no half-drawn picture is shown.
function answered(data = '') {
  const { cols, rows, output, timer } = asked
  clearTimeout(timer); asked = null
  term.write('', () => resize(cols, rows))
  if (output.length || data) term.write(output.join('') + data)
}
function output(data) {
  if (replaying) replayPending.push(data)
  else if (!asked || asked.mode !== 'answer') term.write(data)
  // A computer with the clean redraw sends its whole screen, from a full reset on. Others just go on printing.
  else if (data.startsWith('\x1bc')) { asked.output = []; answered(data) }
  else asked.output.push(data)
}
// Where somebody reads further up: as the letters from there to the end, which are the same at every width.
const letters = row => (term.buffer.active.getLine(row)?.translateToString(true) || '').replace(/[\s\u2500-\u259f]/g, '').length
// A box that grew moves the view up by itself: at the end of what can be scrolled is the end too.
function atEnd() {
  const buffer = term.buffer.active, view = screen.querySelector('.xterm-viewport')
  return buffer.viewportY >= buffer.baseY || !view || view.scrollTop + view.clientHeight >= view.scrollHeight - 2
}
function readingPlace() {
  const buffer = term.buffer.active
  if (atEnd()) return 0
  let after = 0
  for (let row = buffer.viewportY; row < buffer.length; row++) after += letters(row)
  return after
}
function returnTo(place) {
  if (!place) return
  let row = term.buffer.active.length
  for (let after = 0; row > 0 && after < place;) after += letters(--row)
  term.scrollToLine(row)
}
// The browser can report the emptied screen's scroll place after the new screen stands, and xterm then
// goes there: to the top. So the place is kept for a few frames, unless the person scrolls meanwhile.
let holding = 0
function holdPlace(end) {
  const turn = ++holding, row = term.buffer.active.viewportY, cols = term.cols
  let frames = 4
  const hold = () => {
    if (turn !== holding || replaying || (!end && term.cols !== cols)) return
    if (end) term.scrollToBottom()
    else if (term.buffer.active.viewportY !== row) term.scrollToLine(row)
    if (--frames) requestAnimationFrame(hold)
  }
  requestAnimationFrame(hold)
}
for (const name of ['wheel', 'pointerdown', 'keydown']) screen.addEventListener(name, event => { if (name !== 'keydown' || !modifierOnly(event)) holding++ }, { capture: true, passive: true })
new ResizeObserver(scheduleFit).observe(screen)
// A retained tab can become visible without changing the document's native
// visibility. Refit once on return; output kept flowing into xterm's buffer.
new IntersectionObserver(entries => {
  if (entries.some(entry => entry.isIntersecting)) recoverRenderer()
  else clearTimeout(settle)
}).observe(screen)
// A DPI change (moving between 100/125/150% displays) can keep the CSS size
// while changing the cell size; refit so rows still fit the visible area.
function watchScale() {
  const query = matchMedia(`(resolution: ${window.devicePixelRatio}dppx)`)
  query.addEventListener('change', () => { scheduleFit(); watchScale() }, { once: true })
}
watchScale()
function applyAppearance(value) {
  if (!value || typeof value !== 'object') return
  currentAppearance = value
  term.options.fontFamily = typeof value.fontFamily === 'string' && value.fontFamily.trim() ? value.fontFamily : fontFamily
  if (Number.isFinite(value.fontSize)) term.options.fontSize = Math.max(9, Math.min(24, value.fontSize))
  if (Number.isFinite(value.lineHeight)) term.options.lineHeight = Math.max(1, Math.min(2, value.lineHeight))
  if (['block', 'underline', 'bar'].includes(value.cursorStyle)) term.options.cursorStyle = value.cursorStyle
  if (typeof value.cursorBlink === 'boolean') term.options.cursorBlink = value.cursorBlink
  if (Number.isFinite(value.scrollback)) term.options.scrollback = Math.max(0, Math.min(100000, Math.floor(value.scrollback)))
  if (typeof value.copyOnSelect === 'boolean') copyOnSelect = value.copyOnSelect
  if (value.theme && typeof value.theme === 'object') {
    const theme = {}
    for (const name of ['background', 'foreground', 'cursor', 'cursorAccent', 'selectionBackground', ...names]) if (typeof value.theme[name] === 'string' && /^#(?:[0-9a-f]{3,4}|[0-9a-f]{6}|[0-9a-f]{8})$/i.test(value.theme[name])) theme[name] = value.theme[name]
    term.options.theme = theme
    if (theme.background) document.body.style.backgroundColor = theme.background
  }
  scheduleFit()
}
window.chrome?.webview?.addEventListener('message', event => {
  let message = event.data
  if (typeof message === 'string') { try { message = JSON.parse(message) } catch (_) { return } }
  if (!message || typeof message !== 'object') return
  switch (message.type) {
    case 'data': if (typeof message.data === 'string') output(message.data); break
    // Absolute cursor moves and line wrapping belong to the source grid. A
    // replay at the new viewport's grid can place the prompt one cell away.
    // Rebuild at its recorded grid before one natural fit; never nudge the PTY.
    // `redrawn`: the finished screen of a new size. The session has it already.
    case 'replay':
      if (typeof message.data === 'string') {
        const epoch = ++replayGeneration
        const place = message.redrawn === true ? readingPlace() : 0
        replaying = true
        replayPending = []
        const start = () => {
          if (epoch !== replayGeneration) return
          if (Number.isInteger(message.cols) && Number.isInteger(message.rows) && message.cols >= 20 && message.cols <= 500 && message.rows >= 5 && message.rows <= 200) term.resize(message.cols, message.rows)
          term.reset()
          term.write(message.data, finished)
        }
        const finished = () => {
          if (epoch !== replayGeneration) return
          if (replayPending.length) { const pending = replayPending.join(''); replayPending = []; term.write(pending, finished); return }
          replaying = false
          returnTo(place)
          holdPlace(!place)
          if (message.redrawn === true) {
            // It is the answer, unless the box has moved on since.
            if (asked && asked.cols === term.cols && asked.rows === term.rows) { clearTimeout(asked.timer); asked = null }
            // Another device can have given this size: only this window's own change asks again.
            if (moved) { moved = false; applyFit() }
            return
          }
          if (asked) { clearTimeout(asked.timer); asked = null }
          moved = false
          const size = room()
          if (size) fitted = true
          if (size && (size.cols !== term.cols || size.rows !== term.rows)) ask(size)
          send({ type: 'replayed', cols: size?.cols ?? term.cols, rows: size?.rows ?? term.rows })
        }
        // The old picture stands until the new one is whole: both happen in one go.
        term.write('', start)
      }
      break
    case 'resize': scheduleFit(); break
    case 'sizing':
      if (['now', 'screen', 'answer'].includes(message.mode) && message.mode !== sizing) { sizing = message.mode; if (asked) { const { cols, rows } = asked; ask({ cols, rows }) } }
      break
    case 'size': if (asked && asked.cols === message.cols && asked.rows === message.rows) answered(); break
    case 'appearance': applyAppearance(message.appearance); break
    case 'theme': if (message.theme === 'dark' || message.theme === 'light') setTheme(message.theme, message); break
    case 'font':
      if (typeof message.family === 'string' && message.family.trim()) term.options.fontFamily = message.family
      if (Number.isFinite(message.size)) term.options.fontSize = Math.max(9, Math.min(24, message.size))
      scheduleFit(); break
    case 'clear': term.clear(); break
    case 'paste': if (typeof message.text === 'string') { forgetHighlighted(); term.paste(message.text) } break
    case 'copy': if (selectedText()) send({ type: 'copy', text: selectedText() }); break
    case 'copyOnSelect': copyOnSelect = message.enabled === true; break
    case 'focus': term.focus(); break
    case 'find':
      if (typeof message.query === 'string') {
        if (!message.query) search.clearDecorations()
        else if (message.direction === 'previous') search.findPrevious(message.query, { decorations: {} })
        else search.findNext(message.query, { decorations: {} })
        if (message.query) highlighted = term.getSelection()
      }
      break
  }
})
scheduleFit()
send({ type: 'ready' })
