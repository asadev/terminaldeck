// Own terminal renderer only. No keeper connection, shell or user session.
// A panel's slide gives the session one size, and the picture changes once.
import { chromium } from 'playwright'
import assert from 'node:assert/strict'
const browser = await chromium.launch({ headless: true, ...(process.env.CHROME_PATH ? { executablePath: process.env.CHROME_PATH } : {}) })
let passed = 0
async function check(name, sizing, run) {
  const page = await browser.newPage({ viewport: { width: 1200, height: 600 } })
  await page.addInitScript(() => {
    window.messages = []; const listeners = []
    window.chrome = { webview: { postMessage: m => window.messages.push(m), addEventListener: (_, f) => listeners.push(f) } }
    window.hostSend = m => listeners.forEach(f => f({ data: m }))
  })
  await page.goto(new URL('../../src/TerminalDeck.App/Assets/terminal/index.html', import.meta.url).href)
  await page.waitForFunction(() => window.messages.some(m => m.type === 'resize'))
  await page.waitForTimeout(400) // The bundled face has loaded and the box is at rest.
  const post = message => page.evaluate(m => window.hostSend(m), message)
  const sizes = () => page.evaluate(() => window.messages.filter(m => m.type === 'resize').map(({ cols, rows }) => ({ cols, rows })))
  // The terminal's own size, from its answer to "where is the cursor" after a move to the far corner.
  const grid = async () => {
    await page.evaluate(() => { window.messages = window.messages.filter(m => m.type !== 'input'); window.hostSend({ type: 'data', data: '\x1b7\x1b[999;999H\x1b[6n\x1b8' }) })
    await page.waitForFunction(() => window.messages.some(m => m.type === 'input'), null, { timeout: 3000 })
    const [, rows, cols] = /\[(\d+);(\d+)R/.exec(await page.evaluate(() => window.messages.find(m => m.type === 'input').data))
    return { cols: Number(cols), rows: Number(rows) }
  }
  const found = async query => {
    await page.evaluate(q => { window.messages = window.messages.filter(m => m.type !== 'findResult'); window.hostSend({ type: 'find', query: q }) }, query)
    await page.waitForFunction(() => window.messages.some(m => m.type === 'findResult'))
    return page.evaluate(() => window.messages.filter(m => m.type === 'findResult').at(-1).count)
  }
  const slide = async (from, to) => { for (let i = 1; i <= 12; i++) { await page.setViewportSize({ width: Math.round(from + (to - from) * i / 12), height: 600 }); await page.waitForTimeout(16) } }
  try {
    await post({ type: 'sizing', mode: sizing })
    const wide = (await sizes()).at(-1)
    await page.evaluate(() => { window.messages.length = 0 })
    await run({ page, post, sizes, grid, found, slide, wide })
    passed++; console.log('PASS ' + name)
  } catch (error) { console.error('FAIL ' + name + ': ' + error.message); process.exitCode = 1 } finally { await page.close() }
}
const rows = (count, letters) => Array.from({ length: count }, (_, i) => `row${String(i).padStart(3, '0')} ` + 'x'.repeat(letters)).join('\r\n')

await check('a plain program gets one size when the slide ends', 'now', async t => {
  await t.slide(1200, 700); await t.page.waitForTimeout(400)
  const sizes = await t.sizes(); assert.equal(sizes.length, 1); assert.ok(sizes[0].cols < t.wide.cols); assert.deepEqual(await t.grid(), sizes[0])
})
await check('Claude Code: the old picture stands, then one finished screen', 'screen', async t => {
  await t.post({ type: 'data', data: rows(80, 90) })
  await t.slide(1200, 700); await t.page.waitForTimeout(300)
  const sizes = await t.sizes(); assert.equal(sizes.length, 1); assert.deepEqual(await t.grid(), t.wide, 'nothing is cut before the answer')
  await t.post({ type: 'data', data: '\r\nstill the old size' }); assert.equal(await t.found('still the old size'), 1)
  await t.post({ type: 'replay', redrawn: true, ...sizes[0], data: rows(80, 20) + '\r\nafresh' })
  await t.post({ type: 'data', data: ' and what came next' })
  await t.page.waitForTimeout(200)
  assert.deepEqual(await t.grid(), sizes[0]); assert.equal(await t.found('row079'), 1); assert.equal(await t.found('afresh and what came next'), 1); assert.equal(await t.found('still the old size'), 0)
  await t.page.waitForTimeout(1600); assert.equal((await t.sizes()).length, 1, 'the answer is not asked for again')
})
await check('a session that answers with its size alone', 'screen', async t => {
  await t.slide(1200, 700); await t.page.waitForTimeout(300)
  const [size] = await t.sizes(); await t.post({ type: 'size', cols: size.cols + 1, rows: size.rows }); assert.deepEqual(await t.grid(), t.wide)
  await t.post({ type: 'size', ...size }); assert.deepEqual(await t.grid(), size)
})
await check('no answer: the size is taken anyway', 'screen', async t => {
  await t.slide(1200, 700); await t.page.waitForTimeout(1900); assert.deepEqual(await t.grid(), (await t.sizes())[0])
})
await check('back at the old size before the answer', 'screen', async t => {
  await t.slide(1200, 700); await t.page.waitForTimeout(250); await t.slide(700, 1200); await t.page.waitForTimeout(300)
  const sizes = await t.sizes(); assert.equal(sizes.length, 2); assert.deepEqual(sizes[1], t.wide)
  await t.post({ type: 'replay', redrawn: true, ...sizes[0], data: 'narrow' }); await t.post({ type: 'replay', redrawn: true, ...sizes[1], data: 'wide' })
  await t.page.waitForTimeout(100); assert.deepEqual(await t.grid(), t.wide); assert.equal((await t.sizes()).length, 2)
})
await check('a screen for another device keeps that device size', 'screen', async t => {
  await t.post({ type: 'replay', redrawn: true, cols: 50, rows: 20, data: 'for a phone' }); await t.page.waitForTimeout(400)
  assert.deepEqual(await t.grid(), { cols: 50, rows: 20 }); assert.equal((await t.sizes()).length, 0)
})
await check('another computer: its fresh screen comes with the size', 'answer', async t => {
  await t.post({ type: 'data', data: rows(40, 90) }); await t.slide(1200, 700); await t.page.waitForTimeout(250)
  await t.post({ type: 'data', data: '\r\nprinted before it knew' })
  await t.post({ type: 'data', data: '\x1bc' + rows(40, 20) + '\r\nafresh' })
  assert.equal((await t.sizes()).length, 1); assert.deepEqual(await t.grid(), (await t.sizes())[0]); assert.equal(await t.found('row039'), 1); assert.equal(await t.found('printed before it knew'), 0)
})
await check('another computer: a plain program loses nothing', 'answer', async t => {
  await t.slide(1200, 700); await t.page.waitForTimeout(250); await t.post({ type: 'data', data: 'printed at the new size' }); await t.page.waitForTimeout(900)
  assert.deepEqual(await t.grid(), (await t.sizes())[0]); assert.equal(await t.found('printed at the new size'), 1)
})
await check('reading further up stays where it was', 'screen', async t => {
  await t.post({ type: 'data', data: rows(300, 100) }); await t.page.waitForTimeout(200)
  const top = () => t.page.evaluate(() => { const v = document.querySelector('.xterm-viewport'); return Math.round(v.scrollTop / (document.querySelector('.xterm-screen').offsetHeight / window.shown)) })
  await t.page.evaluate(n => { window.shown = n }, t.wide.rows)
  await t.page.mouse.move(400, 300); await t.page.mouse.wheel(0, -2000); await t.page.waitForTimeout(300)
  const before = await top(); assert.ok(before > 50 && before < 300 - t.wide.rows, 'scrolled up to row ' + before)
  await t.slide(1200, 700); await t.page.waitForTimeout(300); const [size] = await t.sizes()
  // The same rows, each on two rows of the narrower screen.
  const data = Array.from({ length: 300 }, (_, i) => `row${String(i).padStart(3, '0')} ` + 'x'.repeat(50) + '\r\n' + 'x'.repeat(50)).join('\r\n')
  await t.post({ type: 'replay', redrawn: true, ...size, data }); await t.page.waitForTimeout(300)
  await t.page.evaluate(n => { window.shown = n }, size.rows)
  assert.ok(Math.abs(await top() - before * 2) <= 1, `row ${before} is at ${await top() / 2}`)
})
for (const [sizing, from, to] of [['screen', 500, 640], ['now', 500, 640], ['now', 640, 500]]) await check(`${sizing}: a box that gets ${to > from ? 'higher' : 'lower'} still shows the end`, sizing, async t => {
  await t.page.setViewportSize({ width: 1200, height: from }); await t.page.waitForTimeout(400)
  const first = (await t.sizes()).at(-1); if (sizing === 'screen') await t.post({ type: 'replay', redrawn: true, ...first, data: rows(300, 60) }); else await t.post({ type: 'data', data: rows(300, 60) })
  await t.page.waitForTimeout(200); await t.page.setViewportSize({ width: 1200, height: to }); await t.page.waitForTimeout(400)
  const size = (await t.sizes()).at(-1); assert.notEqual(size.rows, first.rows)
  if (sizing === 'screen') await t.post({ type: 'replay', redrawn: true, ...size, data: rows(300, 60) })
  await t.post({ type: 'data', data: '\r\nlast row' }); await t.page.waitForTimeout(200)
  const left = await t.page.evaluate(() => { const v = document.querySelector('.xterm-viewport'); return v.scrollHeight - v.clientHeight - v.scrollTop })
  assert.ok(Math.abs(left) <= 2, left + ' px from the end')
})
console.log(passed + '/12 passed')
await browser.close()
