import http from 'node:http';
// Answers once a request is complete; when parsing fails, says how many complete requests came before.
const on = (q, r) => { (q.socket.seen ??= []).push(q); let n = 0; q.on('data', d => n += d.length); q.on('end', () => r.end(String(n))); q.on('error', () => {}); };
http.createServer({ insecureHTTPParser: false, requireHostHeader: true }, on).on('checkContinue', on).on('checkExpectation', on)
  .on('clientError', (e, s) => { if (s.writable) s.end(`HTTP/1.1 299 Seen\r\nContent-Length: ${(s.seen ?? []).filter(q => q.complete).length}\r\n\r\n`); }).listen(+process.argv[2], '127.0.0.1');
