// For tools/compare.py: Go's net/mail and mime on the same messages. Reads what zig-mail-shape
// reads; prints one line of JSON for each: [from, date, subject, media type parameters].
package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"encoding/json"
	"io"
	"mime"
	"net/mail"
	"os"
)

func main() {
	in, out := bufio.NewReader(os.Stdin), bufio.NewWriter(os.Stdout)
	defer out.Flush()
	enc := json.NewEncoder(out)
	for {
		var n uint32
		if binary.Read(in, binary.BigEndian, &n) != nil {
			return
		}
		b := make([]byte, n)
		io.ReadFull(in, b)
		var from, date, subject, params any
		if m, err := mail.ReadMessage(bytes.NewReader(b)); err == nil {
			if l, err := mail.ParseAddressList(m.Header.Get("From")); err == nil {
				x := [][2]string{}
				for _, a := range l {
					x = append(x, [2]string{a.Name, a.Address})
				}
				from = x
			}
			if d, err := m.Header.Date(); err == nil {
				date = d.Unix()
			}
			if s, err := new(mime.WordDecoder).DecodeHeader(m.Header.Get("Subject")); err == nil {
				subject = s
			}
			if t, p, err := mime.ParseMediaType(m.Header.Get("Content-Type")); err == nil {
				params = []any{t, p}
			}
		}
		enc.Encode([]any{from, date, subject, params})
	}
}
