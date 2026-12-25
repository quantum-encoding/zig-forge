// quic-go's side of the interop runs (interop/run.py).
//
//	quicgo echo-server PORT CERT KEY [retry]
//	quicgo echo-client HOST PORT CA STREAMS SIZE
//	quicgo h3-server PORT CERT KEY
//	quicgo h3-client HOST PORT CA REQUESTS SIZE
//
// The HTTP/3 server answers as examples/h3_server.zig does; the client posts SIZE bytes to
// /echo and gets /bytes/SIZE, REQUESTS times at once.
package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/quic-go/quic-go"
	"github.com/quic-go/quic-go/http3"
)

func check(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, "failed:", err)
		os.Exit(1)
	}
}

func atoi(s string) int {
	n, err := strconv.Atoi(s)
	check(err)
	return n
}

func keylog() io.Writer {
	path := os.Getenv("SSLKEYLOGFILE")
	if path == "" {
		return nil
	}
	f, err := os.Create(path)
	check(err)
	return f
}

func serverTLS(cert, key string, alpn string) *tls.Config {
	pair, err := tls.LoadX509KeyPair(cert, key)
	check(err)
	return &tls.Config{Certificates: []tls.Certificate{pair}, NextProtos: []string{alpn}, KeyLogWriter: keylog()}
}

func clientTLS(ca, host, alpn string) *tls.Config {
	pem, err := os.ReadFile(ca)
	check(err)
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(pem)
	return &tls.Config{RootCAs: pool, ServerName: host, NextProtos: []string{alpn}, KeyLogWriter: keylog()}
}

func echoServer(port int, cert, key string, retry bool) {
	conn, err := net.ListenUDP("udp", &net.UDPAddr{Port: port})
	check(err)
	t := &quic.Transport{Conn: conn, VerifySourceAddress: func(net.Addr) bool { return retry }}
	l, err := t.Listen(serverTLS(cert, key, "echo"), &quic.Config{MaxIncomingStreams: 1000})
	check(err)
	fmt.Fprintln(os.Stderr, "listening")
	for {
		c, err := l.Accept(context.Background())
		check(err)
		go func() {
			for {
				s, err := c.AcceptStream(context.Background())
				if err != nil {
					fmt.Fprintln(os.Stderr, "closed:", err)
					return
				}
				go func() { io.Copy(s, s); s.Close() }()
			}
		}()
	}
}

func echoClient(host, port, ca string, count, size int) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	c, err := quic.DialAddr(ctx, net.JoinHostPort(host, port), clientTLS(ca, host, "echo"), nil)
	check(err)
	done := make(chan error, count)
	for i := 0; i < count; i++ {
		s, err := c.OpenStreamSync(ctx)
		check(err)
		go func() {
			data := make([]byte, size)
			rand.Read(data)
			go func() { s.Write(data); s.Close() }()
			got, err := io.ReadAll(s)
			if err == nil && !bytes.Equal(got, data) {
				err = fmt.Errorf("stream %d differs", s.StreamID())
			}
			done <- err
		}()
	}
	for i := 0; i < count; i++ {
		check(<-done)
	}
	check(c.CloseWithError(0, "done"))
	fmt.Printf("ok: %d streams of %d bytes\n", count, size)
}

const alphabet = "abcdefghijklmnopqrstuvwxyz"

func letters(n int) []byte {
	return []byte(strings.Repeat(alphabet, n/26+1))[:n]
}

func h3Server(port int, cert, key string) {
	mux := http.NewServeMux()
	mux.HandleFunc("/bytes/", func(w http.ResponseWriter, r *http.Request) {
		n, err := strconv.Atoi(strings.TrimPrefix(r.URL.Path, "/bytes/"))
		if err != nil {
			http.Error(w, "not a number", 400)
			return
		}
		w.Header().Set("Content-Length", strconv.Itoa(n))
		w.Write(letters(n))
	})
	mux.HandleFunc("/echo", func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			return
		}
		w.Header().Set("Trailer", "X-Length")
		w.Write(body)
		w.Header().Set("X-Length", strconv.Itoa(len(body)))
	})
	conn, err := net.ListenUDP("udp", &net.UDPAddr{Port: port})
	check(err)
	s := http3.Server{Handler: mux, TLSConfig: http3.ConfigureTLSConfig(serverTLS(cert, key, "h3"))}
	fmt.Fprintln(os.Stderr, "listening")
	check(s.Serve(conn))
}

func h3Client(host, port, ca string, count, size int) {
	tr := &http3.Transport{TLSClientConfig: clientTLS(ca, host, "h3")}
	defer tr.Close()
	c := &http.Client{Transport: tr, Timeout: 20 * time.Second}
	base := "https://" + net.JoinHostPort(host, port)
	done := make(chan error, 2*count)
	body := func(r *http.Response, err error, want []byte) error {
		if err != nil {
			return err
		}
		defer r.Body.Close()
		got, err := io.ReadAll(r.Body)
		if err == nil && (r.StatusCode != 200 || r.ProtoMajor != 3 || !bytes.Equal(got, want)) {
			err = fmt.Errorf("status %d proto %s length %d", r.StatusCode, r.Proto, len(got))
		}
		return err
	}
	for i := 0; i < count; i++ {
		go func() {
			r, err := c.Get(base + "/bytes/" + strconv.Itoa(size))
			done <- body(r, err, letters(size))
		}()
		go func() {
			data := make([]byte, size)
			rand.Read(data)
			r, err := c.Post(base+"/echo", "application/octet-stream", bytes.NewReader(data))
			done <- body(r, err, data)
		}()
	}
	for i := 0; i < 2*count; i++ {
		check(<-done)
	}
	fmt.Printf("ok: %d requests of %d bytes\n", 2*count, size)
}

func main() {
	a := os.Args
	switch a[1] {
	case "echo-server":
		echoServer(atoi(a[2]), a[3], a[4], len(a) > 5)
	case "h3-server":
		h3Server(atoi(a[2]), a[3], a[4])
	case "h3-client":
		h3Client(a[2], a[3], a[4], atoi(a[5]), atoi(a[6]))
	case "echo-client":
		echoClient(a[2], a[3], a[4], atoi(a[5]), atoi(a[6]))
	}
}
