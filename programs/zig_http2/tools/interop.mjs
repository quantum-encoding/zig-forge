// Both directions against implementations we did not write.
//
//     zig build -Doptimize=ReleaseSafe
//     (cd examples/tls && zig build -Doptimize=ReleaseSafe)
//     node tools/interop.mjs zig-out/bin <h2spec or -> [examples/tls/zig-out/bin]
//
// Our server over plain TCP, and with the third argument the same over TLS 1.3 with ALPN:
// h2spec (strict), curl, Node's http2 client. The certificate is made here with openssl.
// Our client, the same two ways: Node's http2 server, and over TLS servers it must refuse. (curl and Node both sit on nghttp2; h2spec is Go.)
// Prints one line for each check; exit 1 if any fails.

import http2 from 'node:http2';
import net from 'node:net';
import { spawn, execFile } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { writeFileSync, readFileSync, mkdtempSync } from 'node:fs';
import tls from 'node:tls';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { once } from 'node:events';
import { setTimeout as sleep } from 'node:timers/promises';

const [bin, h2spec, tlsBin] = process.argv.slice(2);
const scratch = mkdtempSync(join(tmpdir(), 'h2interop-'));
const results = { pass: 0, fail: 0 };
const check = (name, ok, detail = '') => {
  results[ok ? 'pass' : 'fail']++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}${ok ? '' : ' ' + detail}`);
};
const sha = (b) => createHash('sha256').update(b).digest('hex');
const run = (cmd, args, env = {}) => new Promise((resolve) =>
  execFile(cmd, args, { env: { ...process.env, ...env }, timeout: 120000, encoding: 'buffer', maxBuffer: 1 << 28 }, (err, stdout, stderr) =>
    resolve({ code: err ? err.code ?? 1 : 0, stdout, stderr })));
const counted = (n) => Buffer.from(Uint8Array.from({ length: n }, (_, i) => i & 255));

async function freePort() {
  const s = net.createServer().listen(0, '127.0.0.1');
  await once(s, 'listening');
  const { port } = s.address();
  s.close();
  await once(s, 'close');
  return port;
}

// A running server of ours, and how the others reach it.
async function start(label, command, args, { scheme = 'http', curl, node = {}, spec = [] }) {
  const port = await freePort();
  const child = spawn(command, [String(port), ...args], { stdio: ['ignore', 'ignore', 'pipe'] });
  let log = '';
  child.stderr.on('data', (d) => { log += d; });
  for (let i = 0; i < 200 && !log.includes('listening'); i++) await sleep(50);
  return { label, child, port, base: `${scheme}://localhost:${port}`, curl, node, spec };
}

const targets = [await start('h2c', join(bin, 'h2c-server'), [], {
  curl: ['--http2-prior-knowledge', '-4'], node: { family: 4 },
})];
async function certificate(name, subject) {
  const [cert, key] = [join(scratch, name + '-cert.pem'), join(scratch, name + '-key.pem')];
  const made = await run('openssl', ['req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-days', '2',
    '-subj', '/CN=' + subject, '-addext', 'subjectAltName=DNS:localhost', '-keyout', key, '-out', cert]);
  if (made.code !== 0) throw new Error(made.stderr.toString());
  return { cert, key };
}
const [ours, impostor, stranger] = tlsBin
  ? [await certificate('ours', 'localhost'), await certificate('impostor', 'localhost'), await certificate('stranger', 'stranger')] : [];
if (tlsBin) {
  const { cert, key } = ours;
  // Verified by curl and Node; h2spec has no way to be given a CA, hence -k.
  targets.push(await start('tls', join(tlsBin, 'h2-server'), [cert, key], {
    scheme: 'https', curl: ['--http2', '-4', '--cacert', cert], node: { family: 4, ca: readFileSync(cert) }, spec: ['-t', '-k'],
  }));
}

async function curlToOurs({ label, base, curl: how }) {
  const curl = (...a) => run('curl', ['-s', '-m', '60', ...how, ...a]);
  let r = await curl('-w', '%{http_version} %{http_code}', base + '/');
  check(label + ' curl: GET', r.stdout.toString() === 'hello over HTTP/2\n2 200', r.stdout.toString());
  r = await curl('-I', base + '/');
  check(label + ' curl: HEAD', /^HTTP\/2 200/.test(r.stdout) && /content-length: 18/.test(r.stdout), r.stdout.toString());
  const body = randomBytes(5_000_000);
  const file = join(scratch, label + '-body');
  writeFileSync(file, body);
  r = await curl('--data-binary', '@' + file, base + '/echo');
  check(label + ' curl: POST of 5 MB echoed', sha(r.stdout) === sha(body), String(r.stdout.length));
  r = await curl(base + '/bytes/30000000');
  check(label + ' curl: 30 MB streamed', sha(r.stdout) === sha(counted(30_000_000)), String(r.stdout.length));
  r = await curl('--no-buffer', '-D', '-', base + '/trailers');
  check(label + ' curl: trailers', /content\n/.test(r.stdout) && /x-checksum: abc/.test(r.stdout), r.stdout.toString());
  r = await curl('-H', 'x-big: ' + 'a'.repeat(20000), base + '/fields');
  check(label + ' curl: 20 kB field', r.stdout.toString().includes('x-big: ' + 'a'.repeat(20000)), String(r.stdout.length));
  r = await curl('-w', '%{http_code}', '-H', 'x-big: ' + 'a'.repeat(31000), '-H', 'x-more: ' + 'b'.repeat(3000), base + '/');
  check(label + ' curl: header list over the limit is 431', r.stdout.toString() === '431', r.stdout.toString());
  r = await curl('--parallel', '--parallel-max', '50', ...Array.from({ length: 200 }, () => base + '/'));
  check(label + ' curl: 200 requests, 50 at a time', r.stdout.toString() === 'hello over HTTP/2\n'.repeat(200), String(r.stdout.length));
}

function nodeRequest(session, headers, body, trailers) {
  return new Promise((resolve, reject) => {
    const req = session.request(headers, { endStream: body === undefined, waitForTrailers: !!trailers });
    const chunks = [];
    const out = {};
    req.on('response', (h) => { out.headers = h; });
    req.on('trailers', (t) => { out.trailers = t; });
    req.on('data', (d) => chunks.push(d));
    req.on('error', reject);
    req.on('close', () => { out.body = Buffer.concat(chunks); resolve(out); });
    if (trailers) req.on('wantTrailers', () => req.sendTrailers(trailers));
    if (body !== undefined) req.end(body);
  });
}

async function nodeToOurs({ label, base, node, curl }) {
  const session = http2.connect(base, { ...node, settings: { initialWindowSize: 1000, headerTableSize: 0, enablePush: false } });
  session.on('error', () => {});
  let r = await nodeRequest(session, { ':path': '/' });
  check(label + ' node client: GET', r.headers[':status'] === 200 && r.body.toString() === 'hello over HTTP/2\n');
  const bodies = Array.from({ length: 50 }, (_, i) => randomBytes(i * 3001));
  const all = await Promise.all(bodies.map((b) => nodeRequest(session, { ':path': '/echo', ':method': 'POST' }, b)));
  check(label + ' node client: 50 echoes at once through 1000-octet windows', all.every((x, i) => x.body.equals(bodies[i])));
  r = await nodeRequest(session, { ':path': '/fields', ':method': 'POST' }, 'x', { 'x-t': 'end' });
  check(label + ' node client: request trailers', r.body.toString().includes('trailer x-t: end'), r.body.toString());
  r = await nodeRequest(session, { ':path': '/trailers' });
  check(label + ' node client: response trailers', r.trailers?.['x-checksum'] === 'abc');
  const rtt = await new Promise((resolve) => session.ping((err, ms) => resolve(err ? null : ms)));
  check(label + ' node client: PING', rtt !== null);
  session.close();

  // CVE-2023-44487: open and cancel until the server has had enough.
  const attacker = http2.connect(base, node);
  let goaway = null;
  attacker.on('goaway', (code) => { goaway = code; });
  attacker.on('error', () => {});
  await once(attacker, 'connect');
  for (let i = 0; i < 60 && goaway === null && !attacker.destroyed; i++) {
    for (let k = 0; k < 20; k++) {
      try {
        const q = attacker.request({ ':path': '/bytes/1000000' });
        q.on('error', () => {});
        setImmediate(() => q.close(http2.constants.NGHTTP2_CANCEL));
      } catch { break; }
    }
    await sleep(5);
  }
  check(label + ' node client: rapid reset is answered ENHANCE_YOUR_CALM', goaway === http2.constants.NGHTTP2_ENHANCE_YOUR_CALM, String(goaway));
  attacker.destroy();
  r = await run('curl', ['-s', '-m', '30', ...curl, base + '/']);
  check(label + ' and other connections are served after it', r.stdout.toString() === 'hello over HTTP/2\n');
}

async function specToOurs({ label, port, spec }) {
  if (!h2spec || h2spec === '-') return console.log('skip h2spec (no path given)');
  const r = await run(h2spec, ['-h', 'localhost', '-p', String(port), ...spec, '--strict', '-o', '2'],
    // The released binary is built with Go 1.12, which has TLS 1.3 only when asked.
    { GODEBUG: 'tls13=1' });
  const text = r.stdout.toString();
  const summary = text.match(/(\d+) tests, (\d+) passed, (\d+) skipped, (\d+) failed/);
  if (summary && summary[4] !== '0') console.log(text.slice(text.indexOf('Failures:')));
  check(`${label} h2spec --strict: ${summary?.[0]}`, summary && summary[1] === summary[2]);
}

// Our client, over TCP or over TLS: a function from port and arguments to what it did.
const plainClient = (port, ...a) => run(join(bin, 'h2c-client'), ['127.0.0.1', String(port), ...a]);
const tlsClient = (port, ...a) => run(join(tlsBin, 'h2-client'), ['127.0.0.1', String(port), 'localhost', ours.cert, ...a]);

async function oursToNode(label, client, secure) {
  const options = {
    // Node's default of 10 MB refuses three 8 MB answers at once, whoever asks.
    maxSessionMemory: 100,
    settings: { initialWindowSize: 5000, maxConcurrentStreams: 100 },
  };
  const s = secure
    ? http2.createSecureServer({ ...options, cert: readFileSync(ours.cert), key: readFileSync(ours.key) })
    : http2.createServer(options);
  s.on('stream', (stream, headers) => {
    stream.on('error', () => {});
    const path = headers[':path'];
    if (path === '/echo') {
      stream.respond({ ':status': 200 });
      stream.pipe(stream);
    } else if (path === '/large') {
      stream.additionalHeaders({ ':status': 103, link: '</a.css>' });
      stream.respond({ ':status': 200, 'x-big': 'b'.repeat(20000) });
      stream.end(counted(8_000_000));
    } else if (path === '/trailers') {
      stream.respond({ ':status': 200 }, { waitForTrailers: true });
      stream.on('wantTrailers', () => stream.sendTrailers({ 'x-t': 'yes' }));
      stream.end('content');
    } else if (path === '/headers') {
      stream.respond({ ':status': 200 });
      stream.end(`${headers[':method']} ${headers[':scheme']} ${headers['user-agent']}`);
    } else {
      stream.respond({ ':status': 404 }, { endStream: true });
    }
  });
  s.listen(0, '127.0.0.1');
  await once(s, 'listening');
  const fetch = (...a) => client(s.address().port, ...a);
  const line = (status, b) => `${status} ${b.length} ${sha(b)}\n`;
  let r = await fetch('/headers', '/none', '/trailers');
  check(label + ' our client to node: GET, 404, trailers', r.stdout.toString() ===
    line(200, Buffer.from(`GET ${secure ? 'https' : 'http'} zig_http2`)) + line(404, Buffer.alloc(0)) + line(200, Buffer.from('content')) + 'trailer x-t: yes\n',
    r.stdout.toString() + r.stderr.toString());
  r = await fetch('/large', '/large', '/large');
  check(label + ' our client to node: 3 x 8 MB at once, after a 103', r.stdout.toString() === line(200, counted(8_000_000)).repeat(3), r.stdout.toString() + r.stderr.toString());
  r = await fetch(...Array(20).fill('/echo'), '--post-bytes', '200000');
  check(label + ' our client to node: 20 posts of 200 kB through 5000-octet windows', r.stdout.toString() === line(200, counted(200_000)).repeat(20), r.stdout.toString() + r.stderr.toString());
  s.close();
}

// Our client to our server, and to servers it must not talk to: the handshake fails, by name.
async function oursOverTls(port) {
  let r = await tlsClient(port, '/', '/echo', '--post-bytes', '900000');
  const [first, second] = r.stdout.toString().split('\n');
  check('tls our client to our server', r.code === 0 && first?.startsWith('200 ') && second === `200 900000 ${sha(counted(900_000))}`,
    r.stdout.toString() + r.stderr.toString());
  const refuses = async (what, error, { cert, key }, name, ALPNProtocols) => {
    let requests = 0;
    const s = tls.createServer({ cert: readFileSync(cert), key: readFileSync(key), ALPNProtocols }, (c) => {
      c.on('data', () => { requests++; });
      c.on('error', () => {});
    });
    s.on('tlsClientError', () => {});
    s.listen(0, '127.0.0.1');
    await once(s, 'listening');
    const got = await run(join(tlsBin, 'h2-client'), ['127.0.0.1', String(s.address().port), name, ours.cert, '/']);
    check(`tls our client refuses ${what}`, got.code === 1 && requests === 0 && got.stderr.toString() === `handshake: ${error}\n`,
      `${got.code} ${requests} ${got.stderr}`);
    s.close();
  };
  await refuses('a certificate with no root of ours above it', 'UnknownCa', stranger, 'localhost', ['h2']);
  // Its issuer has the name of our root, but not its key.
  await refuses('a certificate that only looks like ours', 'BadCertificate', impostor, 'localhost', ['h2']);
  await refuses('a certificate for another name', 'CertificateNameMismatch', ours, 'example.com', ['h2']);
  await refuses('a server that chooses no protocol', 'NoApplicationProtocol', ours, 'localhost', undefined);
}

// ALPN, RFC 7301 and RFC 9113 §3.2: "h2" is agreed, and nothing else gets past the handshake.
async function alpn({ label, port, node }) {
  const attempt = (ALPNProtocols) => new Promise((resolve) => {
    const s = tls.connect({ host: 'localhost', servername: 'localhost', port, ALPNProtocols, ...node }, () => {
      resolve(`${s.getProtocol()} ${s.alpnProtocol}`);
      s.destroy();
    });
    s.on('error', (e) => resolve(e.code));
  });
  let got = await attempt(['http/1.1', 'h2']);
  check(label + ' ALPN: h2 chosen, TLS 1.3', got === 'TLSv1.3 h2', got);
  for (const offer of [['http/1.1'], undefined]) {
    got = await attempt(offer);
    check(`${label} ALPN: refused when the client offers ${offer ?? 'nothing'}`, /ALERT_NO_APPLICATION_PROTOCOL/.test(got), got);
  }
}

// Independent of each other, so all at once.
await Promise.all([
  oursToNode('h2c', plainClient, false),
  ...(tlsBin ? [oursToNode('tls', tlsClient, true), oursOverTls(targets[1].port)] : []),
  ...targets.flatMap((t) => [specToOurs(t), curlToOurs(t), nodeToOurs(t)]),
  ...targets.filter((t) => t.label === 'tls').map(alpn),
]);
for (const { label, child } of targets) {
  check(label + ' our server is still running', child.exitCode === null);
  child.kill();
}
console.log(`${results.pass} passed, ${results.fail} failed`);
process.exit(results.fail ? 1 : 0);
