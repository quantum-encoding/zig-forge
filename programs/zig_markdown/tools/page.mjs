// What a browser makes of the pages: node page.mjs BATCH SECONDS SEED      (npm: jsdom, dompurify)
//
// Random documents of HTML that wants out, and of Markdown around it, are converted with raw HTML
// left out, escaped and sanitized. Each page is parsed in the middle of another. There may be no
// element, attribute or address but those that zig_markdown says it lets through, DOMPurify must
// find nothing to remove, and the page around it must be as it was.
import { JSDOM } from 'jsdom'
import createDOMPurify from 'dompurify'
import { execFileSync } from 'node:child_process'
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'

const [batch, seconds, first] = process.argv.slice(2)
let window, purify, document

let state = BigInt(first) + 1n
function random(n) { // xorshift64*
  state ^= state >> 12n; state = BigInt.asUintN(64, state ^ (state << 25n)); state ^= state >> 27n
  return Number(BigInt.asUintN(64, state * 2685821657736338717n) >> 33n) % n
}
const pick = (list) => list[random(list.length)]

const names = 'a abbr b blockquote br caption center code dd del details div dl dt em figure h1 h2 hr i img ins li mark ol p pre q rp rt ruby s span strong sub summary table tbody td tfoot th thead tr tt u ul var wbr ' +
  'script style iframe object embed svg math title textarea xmp noscript noembed noframes template select option plaintext form input button base link meta body html head frameset frame marquee foreignObject desc mtext mglyph annotation-xml image audio video isindex listing nobr col colgroup'
const elements = names.split(' ')
const urls = ['javascript:alert(1)', 'java&#10;script:alert(1)', 'java\tscript:alert(1)', '&#1;javascript:alert(1)', 'javascript&colon;alert(1)', 'JaVaScRiPt:1', 'data:text/html,<script>', 'data:image/svg+xml,<svg>', 'data:image/png,x', 'https://e.x/', '//e.x', '/x', '#x', 'vbscript:1', '\\\\e.x', ' javascript:1', 'java\\script:1', '&Tab;javascript:1', 'x&quot; onerror=1 "', "x' onerror=1 '"]
const attributes = ['onerror=alert(1)', 'onclick="x"', 'style="position:fixed"', 'id=after', 'class=x', 'name=body', 'title="a&quot;><script>"', "title='a\"b'", 'align=center', 'align="x"', 'width=100%', 'height="1"', 'colspan=2', 'rowspan=9999', 'open', 'start=3', 'formaction=x', 'srcset=x', 'xlink:href=x', 'srcdoc="<b>"', 'title=`<a`', '/', '\n']
const marks = ['*', '**', '_', '~~', '`', '```\n', '[', ']', '](', ')', '![', '> ', '- ', '1. ', '# ', '\n', '\n\n', '    ', '|', '\n|-|\n', '[^a]', '\n\n[^a]: ', '\\', '&lt;', '&amp;', '&', '<', '>', '"', "'", 'x', ' ', 'text', '<!--', '-->', '--!>', '<!-->', '<![CDATA[', ']]>', '<?', '?>', '<!DOCTYPE x>', '</', 'www.e.x', '\n[a]: ', '[a]', '\0', '\v', '\f', '\r']

function piece() {
  switch (random(8)) {
    case 0: case 1: return `<${pick(elements)}>`
    case 2: return `</${pick(elements)}>`
    case 3: return `<${pick(elements)} ${pick(attributes)} ${pick(attributes)}>`
    case 4: return `<${pick(['a href', 'img src'])}=${pick(['"', "'", ''])}${pick(urls)}${pick(['"', "'", ''])}>`
    case 5: return `${pick(['', '!'])}[x](${pick(['', '<'])}${pick(urls)}${pick(['', '>', ' "t\\"t"', " 'a<b'"])})`
    default: return pick(marks)
  }
}

const sanitized = new Set('A ABBR B BLOCKQUOTE BR CAPTION CENTER CITE CODE DD DEL DETAILS DFN DIV DL DT EM FIGCAPTION FIGURE H1 H2 H3 H4 H5 H6 HR I IMG INS KBD LI MARK OL P PRE Q RP RT RUBY S SAMP SMALL SPAN STRIKE STRONG SUB SUMMARY SUP TABLE TBODY TD TFOOT TH THEAD TR TT U UL VAR WBR SECTION INPUT'.split(' '))
const plain = new Set('A BLOCKQUOTE BR CODE DEL EM H1 H2 H3 H4 H5 H6 HR IMG LI OL P PRE STRONG SUP TABLE TBODY TD TH THEAD TR UL SECTION INPUT'.split(' '))
const known = new Set('align alt colspan height href open rowspan src start title width class id type checked disabled aria-label'.split(' '))

function check(html, allowed) {
  document.body.innerHTML = `<div id="before"></div><main>${html}</main><p id="after">text</p>`
  const [before, box, after] = document.body.children
  if (document.body.children.length !== 3 || document.body.childNodes.length !== 3 || box.tagName !== 'MAIN' || after.outerHTML !== '<p id="after">text</p>' || before.outerHTML !== '<div id="before"></div>') return 'the page around it changed'
  for (const e of box.querySelectorAll('*')) {
    if (!allowed.has(e.tagName) || e.namespaceURI !== 'http://www.w3.org/1999/xhtml') return `element ${e.tagName}`
    for (const a of e.attributes) {
      if (!known.has(a.name) && !a.name.startsWith('data-footnote')) return `attribute ${a.name}`
      if (a.name === 'id' && !/^fn(ref)?-/.test(a.value)) return `id ${a.value}`
      if (a.name === 'class' && !/^(language-|footnote)/.test(a.value)) return `class ${a.value}`
      if (a.name === 'href' || a.name === 'src') {
        let scheme = 'https:'
        try { scheme = new URL(a.value, 'https://base.example/').protocol } catch {}
        if (!/^(https?|mailto|ftp|tel|sms|xmpp|ircs?|news|geo|magnet):$/.test(scheme) && !(e.tagName === 'IMG' && /^data:image\/(png|gif|jpeg|webp)[;,]/i.test(a.value))) return `address ${a.value}`
      }
    }
    if (e.tagName === 'INPUT' && (e.type !== 'checkbox' || !e.disabled)) return 'input'
  }
  // It takes any element that holds a comment beside a '<' in text for an attack.
  const comments = document.createTreeWalker(box, window.NodeFilter.SHOW_COMMENT)
  const all = []
  while (comments.nextNode()) all.push(comments.currentNode)
  for (const c of all) {
    if (c.data !== ' raw HTML omitted ') return `comment ${c.data}`
    c.remove()
  }
  // SAFE_FOR_XML is about what quoted text would be if the page were read as something else than HTML.
  purify.sanitize(box.innerHTML, { SAFE_FOR_XML: false, ALLOWED_URI_REGEXP: /^(?:(?:https?|mailto|ftp|tel|sms|xmpp|ircs?|news|geo|magnet):|[^a-z]|[a-z+.-]+(?:[^a-z+.:-]|$))/i })
  const gone = purify.removed
  if (gone.length > 0) return `DOMPurify removes ${gone.map((x) => x.element?.outerHTML ?? x.attribute?.name).join(' ')}`
  return null
}

const dir = mkdtempSync(tmpdir() + '/page-')
const end = Date.now() + seconds * 1000
let count = 0
let bad = 0
while (Date.now() < end && bad < 5) {
  window?.close()
  await new Promise((done) => setImmediate(done)) // or nothing is freed
  window = new JSDOM('').window // jsdom keeps something of every page
  purify = createDOMPurify(window)
  document = window.document
  const docs = Array.from({ length: 500 }, () => Array.from({ length: 1 + random(12) }, piece).join('').replaceAll('\x1e', ''))
  writeFileSync(dir + '/in', docs.join('\x1e'))
  for (const mode of ['safe-', 'escape-', 'sanitize-']) {
    execFileSync(batch, [mode + 'github', dir + '/in', dir + '/out'])
    const pages = readFileSync(dir + '/out', 'utf8').split('\x1e')
    if (pages.length !== docs.length) throw new Error('pages are missing')
    pages.forEach((page, i) => {
      const what = check(page, mode === 'sanitize-' ? sanitized : plain)
      if (what === null || bad >= 5) return
      bad++
      console.log(`${mode}: ${what}\n  ${JSON.stringify(docs[i])}\n  ${JSON.stringify(page)}`)
    })
  }
  count += docs.length
}
rmSync(dir, { recursive: true })
console.log(`${count} documents from seed ${first}, ${bad} bad`)
process.exitCode = bad > 0 ? 1 : 0
