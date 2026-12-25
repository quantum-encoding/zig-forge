// Lists ZIP archives with Go's archive/zip in the form of src/listing.zig.
// usage: go run judge.go FILE...
package main

import (
	"archive/zip"
	"crypto/sha256"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

func escape(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if c := s[i]; c > ' ' && c < 0x7f && c != '\\' {
			b.WriteByte(c)
		} else {
			fmt.Fprintf(&b, "\\x%02x", c)
		}
	}
	if b.Len() == 0 {
		return "-"
	}
	return b.String()
}

func list(path string) error {
	z, err := zip.OpenReader(path)
	if err != nil {
		return err
	}
	defer z.Close()
	for _, f := range z.File {
		r, err := f.Open()
		if err != nil {
			return err
		}
		data, err := io.ReadAll(r)
		if err != nil {
			return err
		}
		m := f.Mode()
		mode := uint32(m.Perm())
		for _, x := range []struct {
			from fs.FileMode
			to   uint32
		}{{fs.ModeSetuid, 0o4000}, {fs.ModeSetgid, 0o2000}, {fs.ModeSticky, 0o1000}} {
			if m&x.from != 0 {
				mode |= x.to
			}
		}
		kind, size, digest, link := "file", len(data), fmt.Sprintf("%x", sha256.Sum256(data)), "-"
		if m.IsDir() {
			kind, size, digest = "dir", 0, "-"
		} else if m&fs.ModeSymlink != 0 {
			kind, size, digest, link = "symlink", 0, "-", escape(string(data))
		}
		sec := f.Modified.Unix()
		if f.ModifiedDate == 0 {
			sec = 315532800 // Month 0 of 1980 is no date. The library makes it 1 January.
		}
		fmt.Printf("%s %o 0 0 - - %d %d.000000000 %s %s %s\n", kind, mode, size, sec, digest, escape(strings.TrimRight(f.Name, "/")), link)
	}
	return nil
}

func main() {
	for _, p := range os.Args[1:] {
		fmt.Println("==", filepath.Base(p))
		if err := list(p); err != nil {
			fmt.Println("!!", err)
		}
	}
}
