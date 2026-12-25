'use strict'
;(async () => {
  const config = JSON.parse(document.getElementById('payload').textContent)
  const root = document.getElementById('body')
  const frames = new Map()
  const send = value => window.chrome.webview.postMessage({ token: config.token, ...value })
  // String documents have an opaque origin, where randomUUID is unavailable.
  const newId = () => Array.from(crypto.getRandomValues(new Uint32Array(4)), word => word.toString(16).padStart(8, '0')).join('')
  const decode = text => new TextDecoder().decode(Uint8Array.from(atob(text), c => c.charCodeAt(0)))
  function theme(value) {
    const changed = config.theme.dark !== value.dark
    config.theme = value
    for (const [key, color] of Object.entries(value.colors)) document.documentElement.style.setProperty('--' + key, color)
    document.body.classList.toggle('dark', value.dark)
    document.documentElement.style.colorScheme = value.dark ? 'dark' : 'light'
    document.getElementById('code-theme').href = 'https://rich-chat.deck.invalid/cdn-assets/styles/github' + (value.dark ? '-dark' : '') + '.min.css'
    if (changed && root.childNodes.length && !config.app) { for (const host of root.querySelectorAll('[data-kind=mermaid] .drawing')) host.replaceChildren(); void renderMessage() }
    for (const [frame, state] of frames) if (!state.app || state.ready) frame.contentWindow.postMessage({ jsonrpc: '2.0', method: 'ui/notifications/host-context-changed', params: { theme: value.dark ? 'dark' : 'light', styles: { variables: { ...Object.fromEntries(Object.entries(value.colors).map(([k,v]) => ['--' + k, v])), ...value.variables } } } }, '*')
  }
  document.documentElement.style.setProperty('--max-visual-height', config.maxVisualHeight + 'px')
  theme(config.theme)
  // A table always stands at the width of the text: short columns keep their natural width, long ones share
  // the rest and wrap. Too many columns for that: every row becomes a block. Nothing scrolls sideways.
  // The Mac draws by the same rule (ChatTableLayout).
  const GAP = 16, MIN_COLUMN = 72
  const measured = new WeakMap()
  const total = values => values.reduce((sum, value) => sum + value, 0)
  // Shares the space by the weight of the text (its square root, so one long column does not starve the others),
  // each column between its lower width and its target.
  function share(lower, targets, space) {
    const upper = lower.map((value, i) => Math.max(value, targets[i]))
    if (total(upper) <= space) return upper
    const at = scale => upper.map((value, i) => Math.min(value, Math.max(lower[i], scale * Math.sqrt(value))))
    let low = 0, high = Math.sqrt(Math.max(...upper))
    for (let i = 0; i < 40; i++) { const middle = (low + high) / 2; if (total(at(middle)) > space) high = middle; else low = middle }
    return at(low)
  }
  function columnWidths({ natural, words }, available) {
    const space = available - (natural.length - 1) * GAP
    // First every column gets its longest word (a very long path may break inside), then its whole text.
    const base = natural.map(() => Math.min(MIN_COLUMN, space / natural.length))
    const whole = share(base, natural.map((value, i) => Math.min(value, words[i], space * 0.4)), space)
    const widths = share(whole, natural, space), sum = total(widths)
    return widths.map(value => value * space / sum)
  }
  // The browser itself measures: links, code and formulas count as they are drawn. Only the body changes, never
  // the message, so the observer below does not answer a measurement with another one.
  const measuring = (read, ...classes) => {
    document.body.classList.add('measuring', ...classes)
    try { return read() } finally { document.body.classList.remove('measuring', ...classes) }
  }
  function prepareTable(table) {
    const wrap = document.createElement('div'); wrap.className = 'table-fit'; table.replaceWith(wrap); wrap.append(table)
    const headers = [], taken = []
    let count = 0
    for (const row of table.rows) {
      let column = 0
      for (const cell of row.cells) {
        while (taken[column] > 0) column++
        if (row.parentElement === table.tHead) headers[column] = cell.textContent.trim()
        cell.dataset.column = column
        cell.classList.toggle('first', column === 0)
        cell.classList.toggle('empty', !cell.textContent.trim() && !cell.querySelector('img,svg,input'))
        if (row.parentElement !== table.tHead && column > 0 && headers[column]) {
          const label = document.createElement('span'); label.className = 'cell-header'; label.textContent = headers[column] + ': '; cell.prepend(label)
        }
        for (let i = 0; i < cell.colSpan; i++) taken[column++] = cell.rowSpan
      }
      count = Math.max(count, column, taken.length)
      for (let i = 0; i < taken.length; i++) if (taken[i] > 0) taken[i]--
    }
    for (const old of table.querySelectorAll('colgroup,table>col')) old.remove()
    const group = document.createElement('colgroup')
    for (let i = 0; i < count; i++) group.append(document.createElement('col'))
    table.prepend(group)
  }
  function fitTables() {
    const tables = Array.from(root.querySelectorAll('.table-fit > table'))
    const fresh = tables.filter(table => !measured.has(table))
    if (fresh.length) {
      const read = () => fresh.map(table => Array.from(table.querySelectorAll('col'), col => Math.max(0, Math.ceil(col.getBoundingClientRect().width) - GAP)))
      const natural = measuring(read), words = measuring(read, 'words')
      // A formula cannot break inside: its column has to hold it whole.
      const solid = measuring(() => fresh.map((table, i) => {
        const widths = natural[i].map(() => 0)
        for (const part of table.querySelectorAll('.katex-base')) { const { column } = part.closest('th,td').dataset; widths[column] = Math.max(widths[column], part.getBoundingClientRect().width) }
        return widths
      }))
      fresh.forEach((table, i) => measured.set(table, { natural: natural[i], words: words[i], solid: solid[i] }))
    }
    // The form follows the width without a scroll bar: one that comes and goes while the box grows cannot flip it.
    const bar = window.innerWidth - document.documentElement.clientWidth
    for (const table of tables) {
      const size = measured.get(table), width = table.parentElement.clientWidth, count = size.natural.length
      if (!width || !count) continue
      const blocks = count > 1 && (Math.floor((width + bar) / (MIN_COLUMN + GAP)) < count ||
        columnWidths(size, width + bar - GAP).some((value, i) => value + 1 < size.solid[i]))
      if (table.classList.contains('blocks') !== blocks) table.classList.toggle('blocks', blocks)
      if (blocks) continue
      const cols = table.querySelectorAll('col')
      // Column edges stand on whole screen pixels at 125, 150 and 175 % too: a tinted row shows no seam.
      const step = [1, 2, 4].find(value => Number.isInteger(value * devicePixelRatio)) || 1
      const snap = value => Math.round(value / step) * step
      let edge = 0
      columnWidths(size, width - GAP).forEach((value, i) => {
        const next = snap(edge + value + GAP) - snap(edge) + 'px'
        edge += value + GAP
        if (cols[i].style.width !== next) cols[i].style.width = next
      })
    }
  }
  const measureAgain = () => { for (const table of root.querySelectorAll('.table-fit > table')) measured.delete(table) }
  const resize = () => {
    fitTables()
    let width
    if (config.fitContent) {
      const previous = root.style.width
      root.style.width = 'max-content'
      width = measuring(() => Math.ceil(root.getBoundingClientRect().width))
      root.style.width = previous
    }
    send({ type: 'size', height: Math.ceil(root.getBoundingClientRect().height), width })
  }
  // Measured on DOM changes and timers too: a page that is not on screen (a hidden window, a background
  // check) paints no frame, so a ResizeObserver alone can leave the box at its starting height.
  let resizing = 0
  const soon = () => { if (!resizing) resizing = setTimeout(() => { resizing = 0; resize() }, 30) }
  new ResizeObserver(resize).observe(root)
  // Measuring a hugging bubble temporarily changes this root's width. Ignore
  // that style mutation so measurement cannot schedule itself forever.
  new MutationObserver(records => {
    if (records.some(record => record.type !== 'attributes' || record.target !== root || record.attributeName !== 'style')) soon()
  }).observe(root, { subtree: true, childList: true, attributes: true, characterData: true })
  window.addEventListener('load', soon)
  if (document.fonts) document.fonts.ready.then(() => { measureAgain(); soon() })
  // A picture inside a cell has its size only now.
  root.addEventListener('load', event => { if (event.target.closest?.('table')) { measureAgain(); soon() } }, true)
  window.chrome.webview.addEventListener('message', event => {
    const value = event.data
    if (value.type === 'theme') theme(value.theme)
    if (value.type === 'content') { config.html = value.html; void renderMessage() }
    if (value.type === 'rpc') for (const [frame, state] of frames) if (state.id === value.frame) frame.contentWindow.postMessage(value.reply, '*')
  })
  window.addEventListener('message', event => {
    const entry = Array.from(frames).find(([frame]) => frame.contentWindow === event.source)
    if (event.origin !== 'null' || !entry || !event.data || typeof event.data !== 'object') return
    const [frame, state] = entry
    if (event.data.deckSize !== undefined) { frame.style.height = Math.max(64, Math.min(config.maxVisualHeight, Number(event.data.deckSize) || 64)) + 'px'; resize(); return }
    if (!state.app || event.data.jsonrpc !== '2.0') return
    if (event.data.method === 'ui/notifications/initialized') state.ready = true
    if (event.data.method === 'ui/notifications/size-changed') { frame.style.height = Math.max(64, Math.min(config.maxVisualHeight, Number(event.data.params?.height) || 64)) + 'px'; resize(); return }
    // Only the native host can authorize a call; the app never chooses its server.
    send({ type: 'app-rpc', frame: state.id, request: event.data })
  })
  // The drawing reports its height on resize, DOM changes, load, fonts and a few timers, so it is measured
  // whether or not the window is on screen. The host still caps it at the visual maximum.
  const bootstrap = `<script>(()=>{let p=0,l=-1;const m=()=>{p=0;const h=document.documentElement.scrollHeight;if(h!==l){l=h;parent.postMessage({deckSize:h},'*')}};const s=()=>{if(!p)p=setTimeout(m,30)};new ResizeObserver(s).observe(document.documentElement);new MutationObserver(s).observe(document.documentElement,{subtree:true,childList:true,attributes:true,characterData:true});addEventListener('load',s);document.addEventListener('load',s,true);if(document.fonts)document.fonts.ready.then(s);for(const d of [0,150,500,1200,2500,5000])setTimeout(s,d)})();document.addEventListener('click',e=>{const a=e.target.closest('a');if(a){e.preventDefault();parent.postMessage({jsonrpc:'2.0',id:'link-'+Date.now(),method:'ui/open-link',params:{url:a.href}},'*')}});addEventListener('message',e=>{if(e.source!==parent)return;const p=e.data;if(p.method==='ui/notifications/host-context-changed'){for(const [k,v]of Object.entries(p.params.styles.variables))document.documentElement.style.setProperty(k.startsWith('--')?k:'--'+k,v);document.documentElement.style.colorScheme=p.params.theme}});</script>`
  function drawing(host, source, app = null) {
    const id = newId()
    const frame = document.createElement('iframe')
    frame.setAttribute('sandbox', 'allow-scripts')
    frame.setAttribute('referrerpolicy', 'no-referrer')
    frame.setAttribute('allow', "camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'")
    frame.title = app ? 'MCP App' : 'Visual'
    // Apps may request fewer origins. They cannot expand the visual allowlist.
    const requested = app?.resource?._meta?.ui?.csp?.resourceDomains || []
    const cdns = app ? ['https://cdnjs.cloudflare.com', 'https://cdn.jsdelivr.net'].filter(url => requested.includes(url)).join(' ') : 'https://cdnjs.cloudflare.com https://cdn.jsdelivr.net'
    const csp = `default-src 'none'; script-src 'unsafe-inline' ${cdns}; style-src 'unsafe-inline' ${cdns}; img-src data: blob:; font-src data:; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'`
    const colors = Object.entries(config.theme.colors).map(([k,v]) => '--' + k + ':' + v).join(';')
    // Theme variables the drawing instruction names (--text, --muted, --accent, --background).
    frame.srcdoc = `<!doctype html><meta http-equiv="Content-Security-Policy" content="${csp}"><meta name="referrer" content="no-referrer"><style>:root{${colors};--text:var(--ink);color-scheme:${config.theme.dark ? 'dark' : 'light'};color:var(--ink);background:transparent}body{margin:0}img,svg{max-width:100%}</style>${bootstrap}${source}`
    frames.set(frame, { id, app })
    if (app) send({ type: 'app-frame', frame: id })
    host.append(frame)
  }
  async function renderMessage() {
    const oldBlocks = Array.from(root.querySelectorAll('.rich-block'))
    const next = document.createElement('main')
    next.innerHTML = DOMPurify.sanitize(config.html, { ADD_ATTR: ['data-kind', 'data-source'], FORBID_TAGS: ['style', 'script', 'iframe', 'object', 'embed', 'form'], FORBID_ATTR: ['style'] })
    function sync(parent, fresh) {
      const desired = Array.from(fresh.childNodes)
      for (let index = 0; index < desired.length; index++) {
        const node = desired[index]
        const current = parent.childNodes[index]
        const retained = node.nodeType === 1 && node.classList.contains('rich-block') && oldBlocks.find(old => old.dataset.kind === node.dataset.kind && old.dataset.source === node.dataset.source)
        if (retained) {
          oldBlocks.splice(oldBlocks.indexOf(retained), 1)
          if (current !== retained) parent.insertBefore(retained, current || null)
        } else if (current && node.nodeType === 1 && current.nodeType === 1 && node.tagName === current.tagName && node.querySelector('.rich-block')) sync(current, node)
        else if (current) parent.replaceChild(node, current)
        else parent.append(node)
      }
      while (parent.childNodes.length > desired.length) parent.lastChild.remove()
    }
    sync(root, next)
    for (const frame of frames.keys()) if (!root.contains(frame)) frames.delete(frame)
    for (const table of root.querySelectorAll('table')) if (!table.parentElement.classList.contains('table-fit')) prepareTable(table)
    for (const code of root.querySelectorAll('pre code')) {
      if (code.parentElement.previousElementSibling?.classList.contains('copy-code')) continue
      if (code.textContent.length < 200000) try { hljs.highlightElement(code) } catch { /* plain code stays selectable */ }
      const copy = document.createElement('button'); copy.textContent = 'Copy code'; copy.className = 'copy-code'
      copy.onclick = () => send({ type: 'copy', text: code.textContent })
      code.parentElement.before(copy)
    }
    for (const math of root.querySelectorAll('.math')) {
      let expression = math.textContent.trim()
      const displayMode = math.tagName !== 'SPAN' || expression.startsWith('$$')
      if ((expression.startsWith('\\(') && expression.endsWith('\\)')) || (expression.startsWith('\\[') && expression.endsWith('\\]'))) expression = expression.slice(2, -2)
      else expression = expression.replace(/^\${1,2}|\${1,2}$/g, '')
      try { katex.render(expression, math, { displayMode, throwOnError: false, trust: false, strict: 'warn' }) } catch { /* source remains readable */ }
    }
    fitTables() // before the first paint; drawings below may take a while
    mermaid.initialize({ startOnLoad: false, securityLevel: 'strict', flowchart: { htmlLabels: false }, theme: config.theme.dark ? 'dark' : 'default', suppressErrorRendering: true })
    for (const block of root.querySelectorAll('.rich-block')) {
      const source = decode(block.dataset.source)
      const host = block.querySelector('.drawing')
      if (host.childNodes.length) continue
      if (block.dataset.kind === 'visual') drawing(host, source)
      else if (block.dataset.kind === 'svg') {
        const clean = DOMPurify.sanitize(source, { USE_PROFILES: { svg: true, svgFilters: true }, FORBID_TAGS: ['foreignObject', 'script'], FORBID_ATTR: ['href', 'xlink:href'] })
        const img = document.createElement('img'); img.alt = 'SVG drawing'; img.src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(clean); host.append(img)
      } else {
        try { const result = await mermaid.render('diagram-' + newId(), source); host.innerHTML = DOMPurify.sanitize(result.svg, { USE_PROFILES: { svg: true, svgFilters: true } }) }
        catch { const error = document.createElement('p'); error.className = 'error'; error.textContent = 'This diagram could not be drawn. Its source is under Code.'; host.append(error) }
      }
    }
    resize()
    for (const delay of [150, 500, 1200, 2500]) setTimeout(soon, delay)
  }
  if (config.app) drawing(root, config.app.html, config.app)
  else await renderMessage()
  root.addEventListener('click', event => {
      const link = event.target.closest('a')
      if (!link) return
      const target = link.getAttribute('href') || ''
      if (target.startsWith('#')) return
      event.preventDefault(); send({ type: 'link', url: target })
    })
  resize()
})().catch(() => {
  document.getElementById('body').textContent = 'This message could not be drawn. Use Copy to read its source.'
})
