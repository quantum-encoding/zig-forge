// quic-go's side of the interop runs (interop/run.py).
//
//	quicgo echo-server PORT CERT KEY [retry]
//	quicgo echo-client HOST PORT CA STREAMS SIZE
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
	"os"
	"strconv"
	"time"

	"github.com/quic-go/quic-go"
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

func main() {
	a := os.Args
	switch a[1] {
	case "echo-server":
		echoServer(atoi(a[2]), a[3], a[4], len(a) > 5)
	case "echo-client":
		echoClient(a[2], a[3], a[4], atoi(a[5]), atoi(a[6]))
	}
}
