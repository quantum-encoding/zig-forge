// Structure-aware generator: builds small programs from a grammar and evaluates each. The
// same file runs in any engine; its completion value has one line per program, so engines can
// be compared line by line. The caller fills in the seed and the count.
(function () {
  'use strict';
  var state = @SEED@ >>> 0 || 1;
  function rnd(n) { // xorshift32
    state ^= state << 13; state >>>= 0; state ^= state >>> 17; state ^= state << 5; state >>>= 0;
    return state % n;
  }
  function pick(a) { return a[rnd(a.length)]; }
  function times(lo, hi, f, sep) { var n = lo + rnd(hi - lo + 1), a = []; while (n-- > 0) a.push(f()); return a.join(sep === undefined ? ',' : sep); }

  // What a value looks like, without anything an engine may choose.
  var G = (0, eval)('this'), builtin = new Set([Object, Function, Array, String, Number, Boolean, Symbol, BigInt, Date, RegExp, Map, Set, WeakMap, WeakSet, Promise, Error, TypeError, RangeError, SyntaxError, ReferenceError, ArrayBuffer, DataView, Uint8Array, Object.getPrototypeOf(Uint8Array), BigInt64Array, BigUint64Array].map(function (c) { return c.prototype; }).concat([Reflect, JSON, Math, Object.getPrototypeOf([][Symbol.iterator]()), Object.getPrototypeOf(Object.getPrototypeOf([][Symbol.iterator]()))]));
  function show(x, d) {
    d = d || 0;
    switch (typeof x) {
      case 'string': return JSON.stringify(x.length > 200 ? x.slice(0, 200) + '#' + x.length : x);
      case 'number': return Object.is(x, -0) ? '-0' : String(x);
      case 'bigint': return x + 'n';
      case 'symbol': return 'sym(' + x.description + ')';
      case 'function': return 'fn';
      case 'object': break;
      default: return String(x);
    }
    if (x === null) return 'null';
    if (d > 3) return '..';
    // Built-in objects: engines order their keys as they like.
    if (x === G) return 'global';
    if (builtin.has(x)) return 'builtin';
    try {
      if (x instanceof Error) return x.name;
      var t = Object.prototype.toString.call(x).slice(8, -1), out = [];
      if (x instanceof Map || x instanceof Set) { x.forEach(function (v, k) { out.push(show(k, d + 1) + '=>' + show(v, d + 1)); }); return t + '{' + out + '}'; }
      if (x instanceof Date) return 'Date(' + (+x) + ')';
      if (x instanceof RegExp) return String(x) + '@' + x.lastIndex;
      var keys = Reflect.ownKeys(x);
      for (var i = 0; i < keys.length && i < 40; i++) {
        var p = Reflect.getOwnPropertyDescriptor(x, keys[i]);
        if (!p || keys[i] === 'stack') continue;
        out.push((typeof keys[i] === 'symbol' ? show(keys[i]) : keys[i]) + (p.writable === false ? 'r' : '') + (p.enumerable ? '' : 'h') + (p.configurable ? '' : 'p') + ':' + ('value' in p ? show(p.value, d + 1) : 'acc'));
      }
      return t + '{' + out + '}';
    } catch (e) { return 'throws ' + (e && e.name); }
  }

  var depth = 0;
  function deep(f, g) { if (depth > 3) return f(); depth++; try { return g(); } finally { depth--; } }
  var ident = function () { return pick(['a', 'b', 'c', 'o', 's', 'n', 'f', 'm', 't']); };
  var num = function () { return pick(['0', '-0', '1', '2', '3', '5', '7', '-1', '-2', '1.5', '0.1', 'NaN', 'Infinity', '-Infinity', '4294967295', '4294967294', '4294967296', '2147483648', '-2147483649', '9007199254740991', '1e21', '1e-7', '123456789', '0xff', '5e-324', String(rnd(1000)), String(rnd(100) / 8)]); };
  var chars = ['a', 'b', 'ab', 'aab', '', ' ', '0', '12', '-1', '1e3', 'x y', '\\u00e9', '\\u0130', '\\ud83d\\ude00', '\\ud83d', '\\ude00', '$1', '$&', '$<n>', '\\n', '\\u03a3', '\\u00df', '__proto__', 'length', 'constructor', '\\u017f', 'K'];
  var str = function () { return "'" + times(0, 3, function () { return pick(chars); }, '') + "'"; };
  var big = function () { return pick(['0n', '1n', '-1n', '5n', '-7n', '(2n**64n)', '(2n**63n)', '-(2n**64n)', '(2n**127n-1n)', '12345678901234567890n', '(-(2n**63n)-1n)']); };
  var key = function () { return pick(['0', '1', '2', '7', '"x"', '"y"', '"length"', '"-0"', '"1.5"', '"01"', '4294967295', '4294967294', '-1', 'Symbol.iterator', 'Symbol.toPrimitive', '"constructor"', '"valueOf"', '"toString"', '"__proto__"', '2000', '"NaN"']); };
  // Runs in the middle of a native operation, and changes what it is working on.
  var mutate = function () { return 'if(++L>99)throw L;' + pick(['a.length=' + rnd(4), 'a.push(' + num() + ')', 'a.pop()', 'a.shift()', 'a.splice(0,2)', 'a.reverse()', 'delete a[' + rnd(4) + ']', 'delete o.x', 'o.x=[1]', 'o.z={}', 'm.clear()', 'm.set(' + num() + ',1)', 'm.delete(1)', 't.fill(' + rnd(9) + ')', 'a[' + rnd(1500) + ']=1', 'Object.freeze(a)', 'a=[9]', 'o={y:1}', 'n++', 's+="q"', 'Object.defineProperty(a,1,{get(){return n++},configurable:true})', 'throw n', 'throw new RangeError("u")', 'Object.setPrototypeOf(a,null)', 'a.concat(a)', 'for(var ii=0;ii<9;ii++)[ii+"t"].join("w")']); };
  var evil = function () {
    return pick([
      function () { return '{valueOf(){' + mutate() + ';return ' + num() + '}}'; },
      function () { return '{toString(){' + mutate() + ';return ' + str() + '}}'; },
      function () { return '{[Symbol.toPrimitive](h){' + mutate() + ';return h=="number"?' + num() + ':' + str() + '}}'; },
      function () { return '{get length(){' + mutate() + ';return ' + rnd(5) + '},0:' + lit() + ',1:' + lit() + ',get 2(){' + mutate() + ';return 3}}'; },
      function () { return '{get x(){' + mutate() + ';return ' + lit() + '},y:' + lit() + '}'; },
      function () { return '{*[Symbol.iterator](){yield ' + lit() + ';' + mutate() + ';yield ' + lit() + '}}'; },
      function () { return '{[Symbol.iterator](){var i=0;return{next(){' + mutate() + ';return{done:i++>2,value:i}},return(){' + mutate() + ';return{}}}}}'; },
      function () { return 'new Proxy(' + pick(['a', 'o', '{}', '[1,2]', 'f']) + ',{' + times(0, 3, function () {
        return pick(['get(q,k,r){' + mutate() + ';return Reflect.get(q,k,r)}', 'has(q,k){' + mutate() + ';return Reflect.has(q,k)}', 'ownKeys(q){' + mutate() + ';return Reflect.ownKeys(q)}',
          'getOwnPropertyDescriptor(q,k){' + mutate() + ';return Reflect.getOwnPropertyDescriptor(q,k)}', 'set(q,k,v,r){' + mutate() + ';return Reflect.set(q,k,v)}', 'deleteProperty(q,k){return ' + pick(['true', 'false', 'Reflect.deleteProperty(q,k)']) + '}',
          'defineProperty(q,k,d){return ' + pick(['true', 'false', 'Reflect.defineProperty(q,k,d)']) + '}', 'getPrototypeOf(q){return ' + pick(['null', 'Array.prototype', 'q']) + '}', 'ownKeys(){return ' + pick(['["x"]', '["x","x"]', '[]', '["x",1]', '["y","x","0"]']) + '}',
          'getOwnPropertyDescriptor(){return ' + pick(['undefined', '{value:1,configurable:true}', '{value:1}', '{get value(){delete o.x;return 1},configurable:true}', '1']) + '}']);
      }) + '})'; },
    ])();
  };
  var lit = function () { return pick([num, num, str, str, big, function () { return pick(['null', 'undefined', 'true', 'false', '[]', '{}', '[1,2,3]', '[,1]', '[3,[4,[5]]]', '{x:1,y:2}', 'Symbol.iterator', '()=>1', 'function(){return this}', '/a/g']); }])(); };
  var pattern = function () {
    var atom = function () { return pick(['a', 'b', '.', '\\\\d', '\\\\w', '\\\\s', '[ab]', '[^a]', '[a-c\\\\d]', '\\\\b', '^', '$', '(a)', '(?:b)', '(?=a)', '(?!b)', '(?<=a)', '(?<!a)', '\\\\1', '\\\\u{61}', '\\\\ud83d', '\\u00e9', '\\u017f', '(b|a)', '(a|ab)(c|)', '()', 'k', '\\\\W', '\\\\p{L}', '[]', '[^]', '(?<n' + rnd(3) + '>a)', '\\\\k<n0>', '\\\\cA', '\\\\0', '{', ']']); };
    return times(1, 4, function () { return atom() + pick(['', '', '', '*', '+', '?', '*?', '+?', '??', '{2}', '{0,2}', '{1,}?']); }, pick(['', '', '|']));
  };
  var regexp = function () { return "RegExp('" + pattern() + "','" + pick(['', 'g', 'i', 'u', 'gi', 'giu', 'y', 'gy', 's', 'm', 'd', 'gd', 'iu']) + "')"; };
  var fnv = function () { return pick(['(x,i)=>' + expr(), '(x,y)=>{' + mutate() + ';return x}', '(x)=>x', '(x,i)=>i%2', 'function(x){' + mutate() + ';return typeof this}', '(p,x)=>p+x']); };
  var arg = function () { return pick([lit, lit, expr, evil, ident, function () { return String(rnd(5)); }, function () { return String(-rnd(5)); }])(); };
  var args = function (lo, hi) { return times(lo, hi, arg); };
  var arr = function () { return pick(['a', 'a', '[3,1,2]', '[1,,3]', '[' + args(0, 4) + ']', 'Array(3)', 'Array.from(' + arg() + ')', 'Array.of(' + args(0, 3) + ')', '"abc".split("")', 'new (class extends Array{})(1,2,3)', '[...' + evil() + ']']); };
  var typed = function () { return pick(['t', 'new ' + pick(['Uint8Array', 'Int8Array', 'Uint8ClampedArray', 'Int16Array', 'Uint16Array', 'Int32Array', 'Uint32Array', 'Float32Array', 'Float64Array']) + '(' + pick(['4', '[1,2,300,-1]', '[1.5,NaN,-0,1e10]', arr()]) + ')', 'new BigInt64Array([1n,-1n])', 'new BigUint64Array([1n,2n**64n-1n])']); };
  var expr = function () {
    return deep(lit, function () {
      return pick([
        lit, lit, ident, evil,
        function () { return '(' + expr() + pick(['+', '-', '*', '/', '%', '**', '|', '&', '^', '<<', '>>', '>>>', '<', '<=', '>', '==', '!=', '===', '&&', '||', '??', ',']).replace('**', ')**(') + '(' + expr() + '))'; },
        function () { return '(' + pick(['-', '+', '~', '!', 'typeof ', 'void ']) + '(' + expr() + '))'; },
        function () { return '(' + expr() + '?' + expr() + ':' + expr() + ')'; },
        function () { return '(' + arg() + ')' + '[' + key() + ']'; },
        function () { return '(' + arg() + ')?.[' + key() + ']'; },
        function () { return arr() + '.' + pick(['map', 'filter', 'forEach', 'some', 'every', 'find', 'findIndex', 'findLast', 'findLastIndex', 'flatMap', 'reduce', 'reduceRight']) + '(' + fnv() + ')'; },
        function () { return arr() + '.' + pick(['slice', 'splice', 'concat', 'push', 'unshift', 'fill', 'copyWithin', 'indexOf', 'lastIndexOf', 'includes', 'at', 'with', 'toSpliced', 'join', 'flat']) + '(' + args(0, 3) + ')'; },
        function () { return arr() + '.' + pick(['pop', 'shift', 'reverse', 'sort', 'toSorted', 'toReversed', 'toString', 'entries', 'keys']) + '()'; },
        function () { return arr() + '.sort((x,y)=>' + pick(['typeof x<typeof y?-1:typeof x>typeof y?1:0', '0', 'typeof y>typeof x?1:typeof y<typeof x?-1:0']) + ')'; },
        function () { return typed() + '.' + pick(['slice', 'subarray', 'fill', 'copyWithin', 'indexOf', 'lastIndexOf', 'includes', 'at', 'with', 'join', 'set']) + '(' + args(0, 3) + ')'; },
        function () { return typed() + '.' + pick(['map', 'filter', 'some', 'every', 'find', 'reduce']) + '(' + fnv() + ')'; },
        function () { return typed() + '.' + pick(['sort', 'toSorted', 'reverse', 'toReversed']) + '()'; },
        function () { return 'new DataView(new ArrayBuffer(16)).' + pick(['getInt8', 'getFloat64', 'getBigInt64', 'getUint16', 'getFloat32']) + '(' + args(0, 2) + ')'; },
        function () { return '(' + pick([str(), str(), 's', '"aabbab"', '"\\ud83d\\ude00a"', '"abcabc"']) + ').' + pick(['slice', 'substring', 'substr', 'indexOf', 'lastIndexOf', 'includes', 'startsWith', 'endsWith', 'charAt', 'charCodeAt', 'codePointAt', 'at', 'padStart', 'padEnd', 'concat', 'split']) + '(' + args(0, 2) + ')'; },
        function () { return '(' + str() + ').' + pick(['trim', 'trimStart', 'trimEnd', 'toUpperCase', 'toLowerCase', 'normalize', 'isWellFormed', 'toWellFormed']) + '()'; },
        function () { return '(' + str() + ').repeat(' + rnd(4) + ')'; },
        function () { return '(' + pick([str(), '"aabbab"', '"a1b22"', '"\\ud83d\\ude00a"']) + ').' + pick(['replace', 'replaceAll']) + '(' + pick([str, regexp, regexp])() + ',' + pick([str, str, fnv, arg])() + ')'; },
        function () { return '(' + pick([str(), '"aabbab"', '"a1b22"', '"Kk\\u212a"']) + ').' + pick(['match', 'search', 'split', 'matchAll']) + '(' + regexp() + ')'; },
        function () { return '[...(' + pick(['"aabbab"', '"a1b22"']) + ').matchAll(' + "RegExp('" + pattern() + "','g')" + ')]'; },
        function () { return regexp() + '.' + pick(['exec', 'test']) + '(' + pick([str(), '"aabbab"', '"abcab"', evil()]) + ')'; },
        function () { return 'Object.' + pick(['keys', 'values', 'entries', 'freeze', 'seal', 'isFrozen', 'isSealed', 'getOwnPropertyDescriptors', 'getOwnPropertyNames', 'fromEntries', 'preventExtensions']) + '(' + arg() + ')'; },
        function () { return 'Object.assign(' + args(1, 3) + ')'; },
        function () { return 'Object.defineProperty(' + pick(['a', 'o', '{}', '[1,2]', evil()]) + ',' + key() + ',{' + times(0, 4, function () { return pick(['value:' + lit(), 'writable:' + rnd(2), 'enumerable:' + rnd(2), 'configurable:' + rnd(2), 'get(){return 1}', 'set(v){}']); }) + '})'; },
        function () { return 'Reflect.' + pick(['ownKeys', 'has', 'get', 'set', 'deleteProperty', 'getOwnPropertyDescriptor', 'isExtensible', 'getPrototypeOf']) + '(' + pick(['a', 'o', evil()]) + ',' + key() + ',' + arg() + ')'; },
        function () { return 'JSON.stringify(' + arg() + pick(['', ',null,2', ',["x","y",0]', ',(k,v)=>{' + mutate() + ';return v}']) + ')'; },
        function () { return 'JSON.parse(' + pick(["'[1,{\"x\":[2,3]},\"\\\\u0061\"]'", "'{\"__proto__\":1,\"a\":-0}'", str(), num()]) + pick(['', ',function(k,v){' + mutate() + ';return v}']) + ')'; },
        function () { return 'new ' + pick(['Map', 'Set', 'WeakMap', 'WeakSet']) + '(' + arg() + ')'; },
        function () { return '[...m' + pick(['', '.keys()', '.values()', '.entries()']) + ']'; },
        function () { return 'm.forEach((x,k)=>{' + mutate() + '})'; },
        function () { return pick(['Number', 'String', 'BigInt', 'Boolean', 'parseInt', 'parseFloat', 'isNaN', 'Object', 'Array', 'encodeURIComponent', 'decodeURIComponent', 'escape', 'unescape', 'Symbol.for']) + '(' + arg() + ')'; },
        function () { return 'Math.' + pick(['max', 'min', 'floor', 'ceil', 'round', 'trunc', 'sign', 'abs', 'fround', 'clz32', 'imul', 'sqrt']) + '(' + args(0, 3) + ')'; },
        function () { return '(' + num() + ').' + pick(['toString', 'toFixed', 'toExponential', 'toPrecision']) + '(' + pick(['', '2', '10', '16', '36', '1', '21']) + ')'; },
        function () { return 'BigInt.' + pick(['asIntN', 'asUintN']) + '(' + pick(['0', '1', '8', '64', '65']) + ',' + big() + ')'; },
        function () { return 'new Date(' + pick([num(), '2020,1,30', '"2020-02-28"', '"2020-01-01T00:00:00Z"', '8.64e15', '8.64e15+1']) + ').' + pick(['getTime', 'toISOString', 'toJSON', 'getUTCDay', 'getUTCMonth']) + '()'; },
        function () { return 'Date.UTC(' + args(0, 4) + ')'; },
        function () { return '((x,...r)=>[x,r,' + expr() + '])(...' + pick(['a', evil(), arr()]) + ')'; },
        function () { return '(function(x,y=' + expr() + '){' + stmts() + 'return [x,y,arguments.length]})(' + args(0, 3) + ')'; },
        function () { return '`${' + arg() + '}x${' + arg() + '}`'; },
        function () { return '(a' + pick(['[0]', '[1]', '.length', '']) + pick(['=', '+=', '-=', '??=', '||=', '&&=', '**=', '>>>=']) + expr() + ')'; },
        function () { return '(' + pick(['n', 'a[0]', 'o.x', 'a.length']) + pick(['++', '--']) + ')'; },
        function () { return '({...' + arg() + ',' + pick(['x', 'y', '0', '__proto__', '["x"]', 'get x']) .replace(/^get x$/, 'w') + ':' + expr() + '})'; },
        function () { return 'new (class ' + pick(['', 'extends Array', 'extends Map', 'extends Object', 'extends (class{constructor(){this.q=1}})']) + '{#p=' + expr() + ';z=' + expr() + ';static s=1;get g(){return this.#p}has(q){return #p in q}})().g'; },
        function () { return '[...(function*(){' + pick(['yield ' + expr() + ';', 'yield* ' + arg() + ';', 'try{yield 1;' + mutate() + ';yield 2}finally{yield 3}', 'for(var x of ' + arg() + '){if(++L>99)throw L;yield x}']) + 'return 1})()]'; },
        function () { return 'f.' + pick(['call', 'apply', 'bind']) + '(' + pick(['null', 'o', lit()]) + ',' + pick(['a', '[1,2]', lit()]) + ')'; },
        function () { return 'Reflect.construct(' + pick(['Array', 'Object', 'f', 'Map', 'Uint8Array', 'Set']) + ',' + arr() + pick(['', ',Array', ',f']) + ')'; },
        function () { return 'eval(' + pick(["'var e1=1;e1'", "'n'", "'(()=>typeof this)()'", "'let q=1;q'"]) + ')'; },
        function () { return '((c)=>{a.constructor={[Symbol.species]:function(l){' + mutate() + ';return ' + pick(['[]', 'a', '{}', 'new Array(9)', '1', 'Object.freeze([])']) + '}};return a.' + pick(['map(x=>x)', 'slice(0)', 'splice(0,1)', 'concat(1)', 'filter(x=>1)', 'flat()']) + '})()'; },
      ])();
    });
  };
  // One site, run over objects of the same shape that differ in what a shape does not hold.
  var site = function () {
    var fact = function () {
      return 'q=>' + pick(['q', 'Object.freeze(q)', 'Object.seal(q)', 'Object.preventExtensions(q)', 'Object.setPrototypeOf(q,null)', 'Object.setPrototypeOf(q,{x:3,w:4})', 'Object.setPrototypeOf(q,Object.freeze({x:3,w:4}))',
        'Object.setPrototypeOf(q,{set x(v){r.push(v)},set w(v){r.push(v)},get w(){return 5}})', 'Object.setPrototypeOf(q,new Proxy({},{get(z,k){return typeof k=="string"?k:void 0},set(){r.push("set");return true},has(){return true}}))',
        'Object.defineProperty(q,"x",{writable:false})', 'Object.defineProperty(q,"x",{get(){return 6},configurable:true})', 'Object.defineProperty(q,"length",{writable:false})', 'delete q.x', '(q.z=1)', '(q[1]=1)', '(q.length=1)',
        'Object.defineProperty(P,"x",{value:7,writable:false,configurable:true})', 'Object.defineProperty(P,"w",{set(v){r.push(v)},configurable:true})', 'Object.setPrototypeOf(P,{w:8})', 'Object.setPrototypeOf(q,[])', 'Object.setPrototypeOf(q,P)']);
    };
    var make = pick(['{}', '{}', '{x:1}', '{x:1,y:2}', 'Object.create(P)', 'Object.create({__proto__:P})', '[]', '[1,2]', '[,1]', 'new Uint8Array(2)', 'function(){}', '()=>1', 'Object("ab")', 'new Map([[1,2]])', '/a/g', 'new Date(0)', 'new Error', '(function(){return arguments})(1,2)', 'new (class{x=1;y=2})', 'class{static x=1}']);
    var run = pick(['q.x', 'q.w', 'q.x=i', 'q.w=i', 'q.x+=1', 'q.w??=i', 'q.x++', 'delete q.x', 'q.length', 'q.length=i', 'q[0]', 'q[0]=i', 'q[2]=i', 'q[q.length]=i', '"w" in q', 'Array.prototype.push.call(q,i)', 'Array.prototype.unshift.call(q,i)', 'Array.prototype.map.call(q,x=>x)',
      'new X(q)', 'new X(q)', 'new W(q)', 'new W(q)', 'new M(q)', 'new H(q).h()', '({w:1,...q})', '({__proto__:q}).w', '({__proto__:q}).x', '(z=>{z.w=i;return z})({__proto__:q})', 'q instanceof f', '[...q]', '(([x])=>x)(q)', '"aab".replace(q,"c")', 'Object.assign(q,{x:i,w:i})', 'Reflect.set(q,"w",i)', 'Reflect.construct(X,[q],f)', '`${q.w}`']);
    return '/*site*/(()=>{' + pick(['', '"use strict";']) + (rnd(2) ? 'var P={x:0};' : 'var P={};') +
      'class A{constructor(q){return q}}class X extends A{x=1}class W extends A{v=1;w=2}class M extends A{["w"]=1;0=2}class H extends A{#p=1;h(){return this.#p}}' +
      'var r=[],S=[' + times(1, 3, fact) + '];for(var i=0;i<7;i++){var q=' + make + ';try{if(i>2)S[i%S.length](q);r.push(' + run + ')}catch(e){r.push(e.name)}try{r.push(JSON.stringify(q),Object.isExtensible(q),q.x,q.w)}catch(e){r.push(e.name)}}return r})()';
  };
  var stmts = function () { return times(0, 2, stmt, ''); };
  var stmt = function () {
    return deep(function () { return mutate() + ';'; }, function () {
      return pick([
        function () { return expr() .replace(/^(\{|function|class)/, '0,$1') + ';'; },
        function () { return mutate() + ';'; },
        function () { return 'if(' + expr() + '){' + stmts() + '}else{' + stmts() + '}'; },
        function () { return 'for(let i=0;i<' + rnd(4) + ';i++){if(++L>99)throw L;' + stmts() + pick(['', 'if(i==1)continue;', 'if(i==1)break;']) + '}'; },
        function () { return 'for(' + pick(['var', 'let', 'const']) + ' k in ' + arg() + '){if(++L>99)throw L;' + stmts() + 'log.push(k)}'; },
        function () { return 'for(' + pick(['var x', 'let x', 'const [x]', 'let {x}', 'let [x=1,...y]']) + ' of ' + arg() + '){if(++L>99)throw L;' + stmts() + pick(['', 'break;', 'continue;']) + '}'; },
        function () { return 'try{' + stmts() + pick(['', 'throw ' + expr() + ';']) + '}catch' + pick(['(e)', '', '({name})']) + '{' + stmts() + '}' + pick(['', 'finally{' + stmts() + '}']); },
        function () { return 'l:{' + stmts() + 'if(' + expr() + ')break l;' + stmts() + '}'; },
        function () { return 'switch(' + expr() + '){case ' + expr() + ':' + stmts() + 'default:' + stmts() + 'case 1:' + stmts() + '}'; },
        function () { return '{let a=' + expr() + ';' + stmts() + 'log.push(()=>a)}'; },
        function () { return 'var [x,y=' + expr() + ',...z]=' + arg() + ';'; },
        function () { return 'var {x,y:{length:w}=' + arg() + ',...z}=' + arg() + ';'; },
        function () { return '[a[0],o.x]=' + arg() + ';'; },
        function () { return 'do{if(++L>99)throw L;' + stmts() + '}while(n++<3);'; },
        function () { return pick(['var', 'let']) + ' q' + rnd(1e6) + '=' + expr() + ';'; },
      ])();
    });
  };

  var out = [];
  for (var i = 0; i < @COUNT@; i++) {
    depth = 0;
    var src = pick(['', '', '"use strict";']) + 'var L=0,log=[],a=[1,"b",2.5],b=[],c=null,o={x:1,y:"s"},s="str",n=0,m=new Map([[1,a],["k",2],[NaN,3]]),t=new Uint8Array([5,6,7,8]),f=function(x){n++;return x};' + stmts() + 'var res=' + pick([expr, expr, site])() + ';[res,a,o,s,n,m,t,log]';
    var r;
    try { r = show((0, eval)('(function(){' + src.replace(/;\[res,a,o,s,n,m,t,log\]$/, ';return [res,a,o,s,n,m,t,log]') + '})')()); } catch (e) { r = 'throws ' + (e instanceof Error ? e.name : show(e)); }
    out.push(r + '\t' + src);
  }
  return out.join('\n').replace(/[\ud800-\udfff]/g, function (c) { return '\\u' + c.charCodeAt(0).toString(16); });
})()
