#!/usr/bin/env bash
# DNS over TLS from outside: Go's github.com/miekg/dns asks a running dns-server.
#
#   zig build && tools/dot_interop.sh <work-dir>
#
# Downloads the Go module (pinned, checked against sum.golang.org) into <work-dir>.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mkdir -p "${1:?usage: tools/dot_interop.sh <work-dir>}" && cd "$1" && pwd -P)"
PORT="${PORT:-18853}"
export GOPATH="$WORK/gopath" GOCACHE="$WORK/gocache" GOFLAGS="-p=4 -mod=mod"
cd "$WORK"
openssl req -x509 -newkey ed25519 -nodes -keyout dot.key -out dot.crt -days 30 -subj /CN=dot.test -addext subjectAltName=DNS:dot.test 2>/dev/null
cat > go.mod <<'MOD'
module dotclient

go 1.24

require github.com/miekg/dns v1.1.62
MOD
cat > main.go <<'GO'
package main

import (
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"os"
	"time"

	"github.com/miekg/dns"
)

func main() {
	pem, _ := os.ReadFile("dot.crt")
	roots := x509.NewCertPool()
	roots.AppendCertsFromPEM(pem)
	client := &dns.Client{Net: "tcp-tls", Timeout: 5 * time.Second, TLSConfig: &tls.Config{
		ServerName: "dot.test", RootCAs: roots, MinVersion: tls.VersionTLS13, NextProtos: []string{"dot"}}}
	conn, err := client.Dial(os.Args[1])
	if err != nil {
		fmt.Println("FAIL dial:", err)
		os.Exit(1)
	}
	failed := 0
	for _, q := range []struct {
		name  string
		qtype uint16
		rcode int
		want  string
	}{
		{"www.example.com.", dns.TypeA, dns.RcodeSuccess, "192.0.2.100"},
		{"example.com.", dns.TypeMX, dns.RcodeSuccess, "mail.example.com."},
		{"example.com.", dns.TypeNS, dns.RcodeSuccess, "ns1.example.com."},
		{"missing.example.com.", dns.TypeA, dns.RcodeNameError, ""},
		{"example.net.", dns.TypeA, dns.RcodeRefused, ""},
	} {
		m := new(dns.Msg)
		m.SetQuestion(q.name, q.qtype)
		// All on one connection, as RFC 7858 section 3.4 wants.
		r, _, err := client.ExchangeWithConn(m, conn)
		ok := err == nil && r.Rcode == q.rcode && (q.want == "") == (len(r.Answer) == 0)
		if ok && q.want != "" {
			ok = false
			for _, rr := range r.Answer {
				ok = ok || contains(rr.String(), q.want)
			}
		}
		fmt.Println(map[bool]string{true: "ok  ", false: "FAIL"}[ok], q.name, dns.TypeToString[q.qtype], dns.RcodeToString[q.rcode], q.want)
		if !ok {
			fmt.Println(err, r)
			failed++
		}
	}
	fmt.Printf("%d of 5 passed, ALPN %q\n", 5-failed, conn.Conn.(*tls.Conn).ConnectionState().NegotiatedProtocol)
	if failed != 0 {
		os.Exit(1)
	}
}

func contains(s, sub string) bool {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return true
		}
	}
	return false
}
GO
go build -o dotclient .
"$HERE/zig-out/bin/dns-server" -b 127.0.0.1 -p $((PORT + 1)) --dot --dot-port "$PORT" --tls-cert dot.crt --tls-key dot.key \
  -z "$HERE/test-zones/example.com.zone" > server.log 2>&1 &
server=$!
trap 'kill $server 2>/dev/null || true' EXIT
for _ in $(seq 100); do (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && break; sleep 0.1; done
./dotclient "127.0.0.1:$PORT"
