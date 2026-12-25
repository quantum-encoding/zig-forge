// Number formatting and parsing over random bit patterns and edge values. The completion
// value is one line per result; tools/compare_numbers.py runs it here and in Node.
var out = [];
var view = new DataView(new ArrayBuffer(8));
var a = SEED | 1, b = 0x9e3779b9 | 0;
function next() { // xorshift32 pair
  a ^= a << 13; a ^= a >>> 17; a ^= a << 5; b = Math.imul(b + a, 0x85ebca6b) ^ (b >>> 13);
  return b >>> 0;
}
function bits() { view.setUint32(0, next()); view.setUint32(4, next()); return view.getFloat64(0); }
var xs = [0, -0, 1, -1, 0.1, 0.5, 1.5, 2.5, 1e21, 1e-7, 1e-6, 123456789012345680000, 5e-324, 1.7976931348623157e308,
  2.2250738585072014e-308, 2.225073858507201e-308, 9007199254740991, 9007199254740993, 4.35, 1.005, 0.000001, 1e23, 1.45, 8.5e-5,
  NaN, Infinity, -Infinity];
for (var i = 0; i < COUNT; i++) {
  xs.push(bits());                               // any double
  xs.push((next() - 2147483648) / 1000);         // short decimals
  xs.push(next() * Math.pow(10, next() % 40 - 30)); // everyday magnitudes
}
for (var x of xs) {
  var d = next() % 21, r = 2 + next() % 35, s = String(x);
  out.push([s, x.toFixed(d), x.toExponential(d), x.toExponential(), x.toPrecision(d + 1), x.toPrecision(100 - d), x.toString(r),
    Object.is(Number(s), x) || x === 0, parseFloat(s + 'px'), Number(s.slice(0, 9)), Math.fround(x)].join(' '));
}
out.join('\n');
