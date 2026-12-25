// Own terminal renderer only. No keeper connection, shell, clipboard or user session.
// Copy gives what was highlighted until the person clicks, selects again or types.
import { chromium } from 'playwright'
import assert from 'node:assert/strict'
const browser = await chromium.launch({ headless: true, ...(process.env.CHROME_PATH ? { executablePath: process.env.CHROME_PATH } : {}) })
let passed = 0; let total = 0
async function check(name, run) {
  total++
  const page = await browser.newPage({ viewport: { width: 900, height: 500 } }); const errors = []
  page.on('pageerror', error => errors.push(error.message))
  await page.addInitScript(() => {
    window.messages = []; const listeners = []
    window.chrome = { webview: { postMessage: m => window.messages.push(m), addEventListener: (_, f) => listeners.push(f) } }
    window.hostSend = m => listeners.forEach(f => f({ data: m }))
  })
  try {
    await page.goto(new URL('../../src/TerminalDeck.App/Assets/terminal/index.html', import.meta.url).href)
    await page.waitForFunction(() => window.messages.some(m => m.type === 'resize'))
    await page.waitForTimeout(400) // The bundled face has loaded and the box is at rest.
    const post = message => page.evaluate(m => window.hostSend(m), message)
    const print = async data => { await post({ type: 'data', data }); await page.waitForTimeout(100) }
    const size = await page.evaluate(() => window.messages.filter(m => m.type === 'resize').at(-1))
    const box = await page.locator('.xterm-screen').boundingBox()
    const at = (col, row) => [box.x + (col + 0.1) * box.width / size.cols, box.y + (row + 0.5) * box.height / size.rows]
    const drag = async (from, to, row, during) => {
      await page.mouse.move(...at(from, row)); await page.mouse.down(); await page.mouse.move(...at(to, row), { steps: 4 })
      if (during) await during()
      await page.mouse.up()
    }
    // What reaches the host: null when nothing is copied.
    const copied = async ask => {
      await page.evaluate(() => { window.messages = window.messages.filter(m => m.type !== 'copy') })
      await ask(); await page.waitForTimeout(50)
      return page.evaluate(() => window.messages.filter(m => m.type === 'copy').at(-1)?.text ?? null)
    }
    const menu = () => copied(() => post({ type: 'copy' }))
    const keys = () => copied(() => page.keyboard.press('Control+Shift+KeyC'))
    await print('first line\r\nsecond line\r\n')
    await run({ page, post, print, at, drag, copied, menu, keys, size })
    assert.deepEqual(errors, [])
    passed++; console.log('PASS ' + name)
  } catch (error) { console.error('FAIL ' + name + ': ' + error.message); process.exitCode = 1 } finally { await page.close() }
}
const overwrite = '\x1b[1;1Hother words'
await check('the text was printed over', async t => {
  await t.drag(0, 5, 0); await t.print(overwrite)
  assert.equal(await t.menu(), 'first'); assert.equal(await t.keys(), 'first'); assert.equal(await t.menu(), 'first', 'copying twice')
})
await check('the program went to its full-screen view and back', async t => {
  await t.drag(0, 5, 0); await t.print('\x1b[?1049h\x1b[2J\x1b[Hfull screen')
  assert.equal(await t.menu(), 'first'); assert.equal(await t.keys(), 'first')
  await t.print('\x1b[?1049l'); assert.equal(await t.menu(), 'first')
})
await check('the text left the scrollback, and a replay', async t => {
  await t.drag(0, 5, 0); await t.print('more\r\n'.repeat(11000)); assert.equal(await t.menu(), 'first')
  await t.post({ type: 'replay', data: 'afresh' }); await t.page.waitForTimeout(200); assert.equal(await t.menu(), 'first')
})
await check('the program answers itself and asks for the mouse', async t => {
  await t.drag(0, 5, 0); await t.print('\x1b[6n\x1b[c\x1b[?1003h\x1b[?1006h')
  await t.page.mouse.move(...t.at(20, 6)); await t.page.mouse.move(...t.at(30, 8))
  assert.ok(await t.page.evaluate(() => window.messages.some(m => m.type === 'input' && m.data.startsWith('\x1b[<'))), 'the mouse was reported')
  assert.equal(await t.menu(), 'first')
})
await check('printing during the drag', async t => {
  await t.drag(0, 6, 1, () => t.print('third line\r\nfourth line\r\n')); await t.print('\x1b[2J')
  assert.equal(await t.menu(), 'second')
})
await check('a click ends it', async t => {
  await t.drag(0, 5, 0); await t.print('\x1b[?1049h'); await t.page.mouse.click(...t.at(12, 5))
  assert.equal(await t.menu(), null); assert.equal(await t.keys(), null)
})
await check('a right click keeps it, and copy-on-select does not copy again', async t => {
  await t.post({ type: 'copyOnSelect', enabled: true })
  assert.equal(await t.copied(() => t.drag(0, 5, 0)), 'first'); await t.print(overwrite)
  assert.equal(await t.copied(() => t.page.mouse.click(...t.at(3, 0), { button: 'right' })), null); assert.equal(await t.menu(), 'first')
})
await check('a new selection, also over the same cells', async t => {
  await t.drag(0, 5, 0); await t.print(overwrite); await t.page.waitForTimeout(600) // Not a double click.
  await t.drag(0, 5, 0); await t.print('\x1b[1;1Hthird text')
  assert.equal(await t.menu(), 'other')
  await t.page.waitForTimeout(600); await t.page.mouse.dblclick(...t.at(2, 1)); await t.print('\x1b[2J'); assert.equal(await t.menu(), 'second')
})
await check('typing ends it, a lone modifier does not', async t => {
  await t.drag(0, 5, 0); await t.print('\x1b[?1049h'); await t.page.keyboard.press('Shift'); await t.page.keyboard.press('Control'); assert.equal(await t.menu(), 'first')
  await t.page.keyboard.type('z'); assert.equal(await t.menu(), null)
})
await check('a paste ends it', async t => {
  await t.drag(0, 5, 0); await t.print('\x1b[?1049h'); await t.post({ type: 'paste', text: 'pasted' }); assert.equal(await t.menu(), null)
})
await check('a found match is copied as it was found, and output does not replace a hand selection', async t => {
  await t.post({ type: 'find', query: 'second', direction: 'next' }); await t.print('\x1b[?1049h'); assert.equal(await t.menu(), 'second')
  await t.print('\x1b[?1049l'); await t.post({ type: 'find', query: 'second', direction: 'next' }); await t.drag(0, 5, 0)
  await t.print('later\r\n'); await t.page.waitForTimeout(400); assert.equal(await t.menu(), 'first')
})
console.log(`${passed}/${total} passed`)
await browser.close()
