// Random calls into the page from everywhere the page calls back, `seed` deciding all of them.
let state = seed, depth = 0, left = 500;
const rnd = (n) => { state = (Math.imul(state, 1103515245) + 12345) >>> 0; return (state >>> 8) % n; };
const pick = (l) => l[rnd(l.length)];
const long = (c) => c.repeat(rnd(4) ? 1 + rnd(6) : 200);
const held = [], ranges = [], lists = [], walkers = [], roots = [], internals = [];
const keep = (l, x, n) => { if (l.length < n) l.push(x); else l[rnd(n)] = x; return x; };
const attempt = (f) => { try { return f(); } catch (e) { if (!(e instanceof Error) && !(e instanceof DOMException) && e !== 5) throw e; } };

// In the middle of something: change the page, forget nodes, collect.
const inside = () => {
  if (depth > 3 || left <= 0) return;
  depth++;
  try { for (let i = rnd(3); i >= 0; i--) act(); if (rnd(2)) { held.length = rnd(held.length + 1); } if (rnd(2)) gc(); } finally { depth--; }
};

const names = ['x-a', 'x-b', 'b', 'a', 'i', 'div', 'p', 'table', 'tr', 'td', 'select', 'option', 'input', 'form', 'template', 'svg', 'script', 'style', 'textarea', 'span', 'label', 'details', 'summary', 'button', 'fieldset'];
const attrs = ['id', 'class', 'style', 'name', 'value', 'title', 'type', 'form', 'selected', 'checked', 'open', 'onclick', 'href', 'for', 'data-' + 'n'.repeat(200)];
const values = ['a', 'b', 'c', 'checkbox', 'radio', 'date', 'color: red; top: 1px', 'inside()', 'x-a', ''];
const pieces = ['<b><p>1</b>2', '<table>x<tr><td>y<b>z', '<x-a><x-b>1</x-a>', '<a href=q>1<div>2<a>3', '<form id=a><input name=b><select name=c><option>1<option selected>2</select></form>', '<svg><g id=b><title>t', '<template><x-a>', '<i class=c>', 'text', '<p id=a><p id=b><p id=c>', '<details open><summary>s', '<x-b title=1></x-b>'];

// Values that run a script when they are looked at.
const text = (s) => rnd(4) ? s : { toString() { inside(); return s; } };
const number = (n) => rnd(4) ? n : { valueOf() { inside(); return n; } };
const node = () => {
  if (held.length && rnd(3)) return pick(held);
  if (rnd(3) === 0) return keep(held, make(), 12);
  const l = document.querySelectorAll('*');
  return keep(held, l.length ? l[rnd(l.length)] : document, 12);
};
const inner = () => { const n = node(); return n.firstChild && rnd(2) ? keep(held, n.childNodes[rnd(n.childNodes.length)], 12) : n; };
const make = () => {
  switch (rnd(8)) {
    case 0: return document.createTextNode(long('t'));
    case 1: return document.createComment('c');
    case 2: { const f = document.createDocumentFragment(); f.append(document.createElement(pick(names)), 'x', document.createElement(pick(names))); return f; }
    case 3: { const s = document.createElement('script'); s.textContent = 'inside()'; return s; }
    default: return document.createElement(pick(names));
  }
};
const filter = () => ({ get acceptNode() { inside(); return () => { inside(); return 1 + rnd(3); }; } });
const trap = () => new Proxy(pick([{}, HTMLCollection.prototype, NamedNodeMap.prototype]), { has(t, k) { inside(); return rnd(4) === 0; }, get(t, k, r) { inside(); return undefined; }, getPrototypeOf(t) { inside(); return null; } });
const sequence = (f) => ({ [Symbol.iterator]() { let n = 0; return { get next() { inside(); return () => ({ get done() { inside(); return n > 2; }, get value() { inside(); n++; return f(); } }); } }; } });

const acts = [
  () => node().append(rnd(2) ? node() : text('t'), rnd(2) ? node() : text('u')),
  () => node().prepend(inner(), text('v')),
  () => inner().before(node(), text('b')),
  () => inner().after(text('a'), node()),
  () => inner().replaceWith(node(), text('r')),
  () => inner().replaceWith(node()),
  () => node().replaceChildren(node(), node()),
  () => inner().remove(),
  () => { const n = node(); n.insertBefore(node(), n.childNodes[rnd(3)] ?? null); },
  () => { const n = node(); n.replaceChild(node(), n.childNodes[rnd(3)]); },
  () => { node().innerHTML = text(pick(pieces) + pick(pieces)); },
  () => { inner().outerHTML = text(pick(pieces)); },
  () => { inner().textContent = text(long('q')); },
  () => node().insertAdjacentHTML(pick(['beforebegin', 'afterbegin', 'beforeend', 'afterend']), text(pick(pieces))),
  () => node().insertAdjacentElement(text(pick(['beforebegin', 'afterbegin', 'beforeend', 'afterend'])), node()),
  () => node().setAttribute(text(pick(attrs)), text(rnd(2) ? pick(values) : long('w'))),
  () => node().removeAttribute(text(pick(attrs))),
  () => node().toggleAttribute(pick(attrs)),
  () => { const m = node().attributes; const a = m[rnd(m.length)]; m.removeNamedItem(a.name); gc(); node().setAttributeNode(a); a.value = text(long('s')); },
  () => { node().className = text(long('k')); },
  () => { const s = node().style; s.color = text('red'); s.setProperty(text('--' + long('p')), text('1')); s.length; },
  () => node().classList.toggle(pick(['a', 'b', long('l')])),
  () => { const d = node().dataset; d.x = text('1'); delete d.x; },
  () => keep(held, node().cloneNode(rnd(2) === 0), 12),
  () => node().normalize(),
  () => { const r = keep(ranges, new Range(), 4); const a = inner(), b = inner(); r.setStart(a, number(rnd(2))); r.setEnd(b, number(rnd(2))); },
  () => { pick(ranges).deleteContents(); },
  () => { keep(held, pick(ranges).extractContents(), 12); },
  () => { keep(held, pick(ranges).cloneContents(), 12); },
  () => { pick(ranges).insertNode(node()); },
  () => { pick(ranges).surroundContents(node()); },
  () => { const l = keep(lists, pick([() => node().children, () => node().childNodes, () => node().getElementsByTagName(pick(names)), () => document.getElementsByClassName('a'), () => node().attributes, () => node().elements ?? node().options ?? document.forms])(), 6); if (rnd(2)) Object.setPrototypeOf(l, trap()); },
  () => { const l = pick(lists); Object.getOwnPropertyNames(l); l[rnd(3)]; l.a; 'b' in l; for (const x of Object.values(l)) if (x instanceof Node) keep(held, x, 12); },
  () => { keep(walkers, rnd(2) ? document.createTreeWalker(node(), -1, filter()) : document.createNodeIterator(node(), -1, filter()), 4); },
  () => { const w = pick(walkers); for (let i = 0; i < 3; i++) { w.nextNode(); w.previousNode(); w.firstChild?.(); w.nextSibling?.(); w.parentNode?.(); } },
  () => { const o = new MutationObserver((l) => { for (const x of l) if (x.removedNodes.length) keep(held, x.removedNodes[0], 12); inside(); }); o.observe(rnd(2) ? document : node(), { childList: true, subtree: true, attributes: true, characterData: true, attributeOldValue: true }); },
  () => { const n = node(); n.addEventListener(pick(['click', 'focus', 'blur', 'submit', 'invalid', 'reset', 'change', 'input', 'x']), () => inside(), { once: rnd(2) === 0 }); },
  () => { node().dispatchEvent(new Event('x', { bubbles: true })); },
  () => { node().click?.(); },
  () => { node().focus?.(); },
  () => { const f = document.createElement('form'); keep(held, f, 12); document.body?.append(f); f.innerHTML = '<input required name=a><button name=b>'; f.addEventListener('invalid', inside, true); f.addEventListener('formdata', inside); if (rnd(2)) f.requestSubmit(); else { new FormData(f); f.checkValidity(); f.reset(); } },
  () => { const s = document.createElement('select'); keep(held, s, 12); node().append(s); s.length = number(rnd(5)); s[rnd(6)] = document.createElement('option'); s.options.length = rnd(3); s.selectedIndex = number(rnd(3)); s.add(document.createElement('option'), number(rnd(2))); s.selectedOptions.length; s.remove(number(0)); },
  () => { const t = document.createElement('table'); keep(held, t, 12); node().append(t); const r = t.insertRow(number(0)); r.insertCell(number(0)); t.createCaption(); t.deleteRow(number(0)); },
  () => { const n = node(); getComputedStyle(n).color; n.offsetWidth; n.getBoundingClientRect(); },
  () => { new URLSearchParams(sequence(() => [text('k'), text('v')])).toString(); },
  () => { new Blob(sequence(() => text('b'))); },
  () => { node().value = text(pick(['999999-01-01', 'a', '2020-02-02'])); },
  () => { document.title = text('t'); document.dir = text('ltr'); },
  () => { document.adoptNode(inner()); },
  () => { const d = document.implementation.createHTMLDocument('d'); keep(held, d.body, 12); d.body.append(node()); document.body?.append(d.body.firstChild); },
  () => { structuredClone({ get a() { inside(); return [1]; }, get b() { inside(); return new Map([[1, 2]]); } }); },
  () => { console.log({ get a() { inside(); return 1; } }, trap()); },
  () => { document.write(pick(pieces) + '<script>inside()</scr' + 'ipt>'); },
  () => { setTimeout(inside, 0); queueMicrotask(inside); },
  () => { node().querySelectorAll(text(pick(['*', ':invalid', 'x-a > *', 'form:valid', 'option:checked', ':not(b)'])))[0]; },
  () => { node().animate?.([{ opacity: 0 }], number(1)); },
  () => { gc(); },
  () => { const n = node(), r = n.attachShadow({ mode: pick(['open', 'closed']), delegatesFocus: rnd(2) === 0, slotAssignment: pick(['named', 'manual']), clonable: rnd(2) === 0, serializable: true }); r.innerHTML = '<style>:host { color: red } ::slotted(*) { top: 0 }</style><p part=p><slot name=a></slot><x-a></x-a><slot></slot></p>'; keep(held, r, 12); keep(roots, r, 6); },
  () => { const r = pick(roots); keep(held, r.host, 12); keep(held, r.querySelector(pick(['slot', 'x-a', '*'])) ?? r, 12); },
  () => { const r = pick(roots); r.innerHTML = text(pick(pieces) + '<slot></slot>'); },
  () => { const r = pick(roots), s = r.querySelector('slot'); s.name = text(pick(['a', ''])); s.assign?.(node(), r.host.firstChild); for (const n of s.assignedNodes({ flatten: true })) keep(held, n, 12); s.addEventListener('slotchange', inside); },
  () => { node().slot = text(pick(['a', '', 'b'])); },
  () => { const r = pick(roots), c = new CSSStyleSheet(); c.replaceSync('p { color: ' + pick(['red', 'blue']) + ' }'); r.adoptedStyleSheets = sequence(() => c); r.adoptedStyleSheets.push(c); r.adoptedStyleSheets.length = rnd(2); },
  () => { const s = pick(internals).states; Set.prototype[pick(['add', 'delete', 'clear'])].call(s, trap()); },
  () => { const s = pick(internals).states; s.add(text(pick(['a', 'b']))); s.delete(text('a')); node().matches(':state(b)'); },
  () => { pick(roots).host.dispatchEvent(new Event('x', { bubbles: true, composed: true })); inner().dispatchEvent(new Event('x', { bubbles: true, composed: true })); },
  () => { node().getHTML({ serializableShadowRoots: true, get shadowRoots() { inside(); return roots; } }); },
  () => { node().setHTMLUnsafe(text('<div><template shadowrootmode=open><slot></slot><x-b></x-b></template><i>1</i></div>')); },
  () => { const i = pick(internals); i.setFormValue(text('v'), text('w')); i.setValidity({ get customError() { inside(); return true; } }, text('m'), i.shadowRoot?.host); i.form; i.labels.length; i.checkValidity(); i.states.add(text('s')); i.states.forEach(inside); i.setValidity({}); },
  () => { const e = document.createElement('x-b'); keep(held, e, 12); (document.forms[0] ?? document.body).append(e); e.setAttribute('form', 'a'); },
  () => { document.elementsFromPoint(9, 9).forEach((e) => keep(held, e, 12)); for (const e of node()) keep(held, e, 12); },
];
const act = () => { if (left-- > 0) attempt(pick(acts)); };

for (const n of ['x-a', 'x-b']) customElements.define(n, class extends HTMLElement {
  static observedAttributes = ['id', 'class', 'title', attrs[attrs.length - 1]];
  static formAssociated = n === 'x-b';
  constructor() { super(); if (rnd(2)) keep(internals, this.attachInternals(), 6); if (rnd(4) === 0) keep(roots, this.attachShadow({ mode: 'open' }), 6).innerHTML = '<slot></slot>'; inside(); }
  formAssociatedCallback() { inside(); }
  formDisabledCallback() { inside(); }
  formResetCallback() { inside(); }
  connectedCallback() { inside(); }
  disconnectedCallback() { inside(); }
  adoptedCallback() { inside(); }
  attributeChangedCallback() { inside(); }
});
addEventListener('error', (e) => e.preventDefault());
// However little of the page's own scripts the markup left.
const more = () => { for (let i = 0; i < 40; i++) act(); };
addEventListener('load', () => { more(); setTimeout(more, 5); requestAnimationFrame(more); });
