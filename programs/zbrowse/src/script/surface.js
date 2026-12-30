// Uses everything the page is given, wrongly. Called with the names of all interfaces, a seed, and
// which part of all members to take one by one; gives back the function that does the next piece.
(names, seed, part, parts) => {
  const W = window, D = document, { Object, Reflect, Math, Promise, Array, Set, String } = W;
  const { gc, mark } = W, apply = Reflect.apply, own = Reflect.ownKeys, desc = Object.getOwnPropertyDescriptor;
  const inherits = Function.prototype.call.bind(Object.prototype.isPrototypeOf), is = (p, o) => { try { return inherits(p, o) } catch { return false } };
  const make = Document.prototype.createElement, makeNS = Document.prototype.createElementNS, append = Node.prototype.appendChild;
  const removeChild = Node.prototype.removeChild, parentOf = desc(Node.prototype, 'parentNode').get, setText = desc(Node.prototype, 'textContent').set;
  const bodyOf = desc(Document.prototype, 'body').get, rejected = Promise.prototype.catch, imul = Math.imul, floor = Math.floor;
  const doc = (f, ...a) => apply(f, D, a);
  const rnd = n => { seed = (imul(seed, 1664525) + 1013904223) >>> 0; return floor(seed / 4294967296 * n) };
  const pick = a => a[rnd(a.length)];
  const other = D.implementation.createHTMLDocument('other');

  const tags = 'a abbr area article audio b base blockquote body br button canvas caption col colgroup data datalist dd del details dialog div dl dt embed fieldset figure font form frame frameset h1 head hr html i iframe img input ins label legend li link main map marquee menu meta meter nav object ol optgroup option output p param picture pre progress q script select slot source span style summary table tbody td template textarea tfoot th thead time title tr track ul video wbr x-own unheard'.split(' ');
  const svg = 'svg g path circle use text linearGradient image title a unheard'.split(' ');
  const inputs = 'text number date month week time datetime-local range color checkbox radio file submit image email hidden'.split(' ');
  const kinds = [...tags.map(t => () => doc(make, t)), ...inputs.map(t => () => { const e = doc(make, 'input'); e.type = t; return e }), ...svg.map(t => () => doc(makeNS, 'http://www.w3.org/2000/svg', t)), () => doc(makeNS, 'http://www.w3.org/1998/Math/MathML', 'mi'), () => doc(makeNS, 'urn:x', 'x'),
    () => D.createTextNode('text'), () => D.createComment('c'), () => D.createDocumentFragment(), () => D.implementation.createDocumentType('html', '', ''), () => D.createAttribute('x'), () => D.implementation.createHTMLDocument()];
  // Where an element stands when it is used.
  const states = [e => e, e => { append.call(doc(bodyOf), e) }, e => { const b = doc(bodyOf); append.call(b, e); removeChild.call(b, e) }, e => { append.call(other.body, e) }, e => { append.call(doc(make, 'template').content, e) }, e => { append.call(doc(make, 'select'), e) }, e => { append.call(doc(make, 'div'), e) }];
  // Members that were used may have left the page without what this needs.
  const node = (kind, state) => { try { const e = kind(); try { state(e) } catch {} return e } catch { return null } };

  let self = null;
  // What a conversion of an argument may do to the object that waits for it.
  const chaos = () => {
    try {
      const p = self instanceof Node && apply(parentOf, self, []);
      if (rnd(2) && p) removeChild.call(p, self);
      if (!rnd(4)) apply(setText, doc(bodyOf), ['']);
      if (!rnd(4) && self instanceof Element) apply(setText, self, ['']);
      if (!rnd(4) && self instanceof Element) append.call(other.body, self);
    } catch {}
    gc();
  };
  const long = 'x'.repeat(5000), pool = [];
  const values = [undefined, null, true, false, 0, 1, -1, 2, -0.5, NaN, Infinity, -Infinity, 2 ** 31, 2 ** 32 - 1, 2 ** 53, 1e308, '', 'x', 'a b', 'div', '*', '#i', 'beforeend', 'click', '10px', '2020-02-30', 'http://localhost/a', 'blob:http://localhost/x', '\u{1F600}', '\0', '<p id=i><b>', long, 10n, Symbol('s'),
    {}, { length: 5 }, { get x() { throw 1 } }, [], [1, 'x', null], () => {}, function () { return this }, class {}, new Date(NaN), /x/g, new Proxy({}, {}), new Uint8Array(9), new ArrayBuffer(3),
    { toString() { chaos(); return 'x' }, valueOf() { chaos(); return 1 } }, { toString() { throw 1 }, valueOf() { throw 1 } }, { toString() { chaos(); return 'id' }, handleEvent() { chaos() }, acceptNode() { chaos(); return 1 }, then(f) { chaos(); f(1) } }];
  const value = () => rnd(3) || !pool.length ? pick(values) : rnd(4) ? pick(pool) : node(pick(kinds), pick(states));
  const args = () => Array.from({ length: rnd(5) }, value);
  const keep = x => {
    if (x === null || typeof x !== 'object' && typeof x !== 'function' || x === W) return;
    try { if (x instanceof Promise) apply(rejected, x, [() => {}]) } catch {}
    if (pool.length < 300) pool.push(x); else pool[rnd(300)] = x;
  };

  const members = [], classes = [];
  const add = (where, o, proto) => {
    for (const k of own(o)) {
      const d = desc(o, k), n = where + '.' + String(k);
      if (k === 'constructor' || k === 'prototype' || k === 'gc' || k === 'mark') continue;
      if (d.get) members.push({ n: 'get ' + n, f: d.get, proto });
      if (d.set) members.push({ n: 'set ' + n, f: d.set, proto, set: true });
      if (typeof d.value === 'function' && !d.value.prototype) members.push({ n, f: d.value, proto, call: true });
    }
  };
  const language = new Set('eval parseInt parseFloat isNaN isFinite decodeURI decodeURIComponent encodeURI encodeURIComponent escape unescape'.split(' '));
  for (const n of names) {
    const C = W[n];
    if (typeof C !== 'function') continue;
    classes.push(C);
    members.push({ n: 'new ' + n, f: C, make: true });
    add(n + '.prototype', C.prototype, C.prototype);
    add(n, C, null);
  }
  for (const k of own(W)) if (!language.has(k)) { const d = desc(W, k); if (d.get || typeof d.value === 'function' && !d.value.prototype && k !== 'gc' && k !== 'mark') { const o = {}; Object.defineProperty(o, k, d); add('window', o, W) } }

  const use = (m, on, a) => {
    self = on;
    mark(m.n, false);
    try { keep(m.make ? Reflect.construct(m.f, a) : apply(m.f, on, a)) } catch (e) { keep(e) }
    self = null;
  };
  // One of everything a page can hold, so that there are objects to use the members on.
  for (const C of classes) for (const a of [[], ['x'], ['http://localhost/x'], [() => {}], [['x'], 'x'], [D], [{}]]) try { keep(new C(...a)) } catch {}
  for (const m of members) if (m.n.startsWith('get ')) for (const o of [D, W, D.body, D.head, D.styleSheets[0], D.implementation]) try { keep(apply(m.f, o, [])) } catch {}

  const all = m => {
    mark(m.n, true);
    const rows = m.set || m.make ? values.map(v => [v]) : m.call ? [[], ...values.map(v => [v]), ...values.map(v => [pick(values), v]), args(), args(), args()] : [[]];
    if (m.make) return rows.forEach(a => use(m, null, a));
    for (const on of [m.proto, undefined, {}, W, D, pick(pool)]) use(m, on, pick(rows));
    const fit = m.proto ? pool.filter(o => is(m.proto, o)) : [m.f, null];
    const nodes = is(Node.prototype, m.proto ?? {}) || m.proto === Node.prototype || m.proto === EventTarget.prototype;
    if (nodes) for (const k of kinds) for (let i = 0; i < 2; i++) { const e = node(k, pick(states)); if (is(m.proto, e)) use(m, e, pick(rows)) }
    // Every argument at least once, on something it is meant for.
    const fits = nodes ? kinds.filter(k => is(m.proto, node(k, states[0]))) : [];
    for (const a of rows) use(m, fits.length ? node(pick(fits), pick(states)) : fit.length ? pick(fit) : m.proto, a);
  };

  let at = part;
  return random => {
    // Give both documents an empty body again, whatever became of the last one.
    for (const d of [D, other]) try {
      const b = apply(bodyOf, d, []);
      if (b) { apply(setText, b, ['']); continue }
      apply(setText, d, [null]);
      while (d.firstChild) removeChild.call(d, d.firstChild);
      append.call(append.call(d, apply(make, d, ['html'])), apply(make, d, ['body']));
    } catch {}
    if (random) {
      for (let i = 0; i < random; i++) { const m = pick(members), near = m.proto ? pool.filter(o => is(m.proto, o)) : []; use(m, near.length && rnd(8) ? pick(near) : value(), args()) }
      return members.length;
    }
    for (let i = 0; i < 4 && at < members.length; i++, at += parts) all(members[at]);
    return at < members.length ? 0 : members.length;
  };
}
