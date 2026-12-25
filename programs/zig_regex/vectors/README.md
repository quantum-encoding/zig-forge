# Test vectors

| Here | From | sha256 of the source |
|---|---|---|
| `re2/re2-exhaustive.txt.zst` | `src/regexp/testdata/re2-exhaustive.txt.bz2` of Go 1.25.0, unpacked and packed again with `zstd -19 --long=27`. RE2 wrote it (`make log`); Go keeps a copy | `f1253bff45157cd2a71d7729e11a19ad8ae15efdc0af00fe0939289e6e1a4ec8`; unpacked `928b1d9f2428385e4fbce4354ca987c68a169f76f86394291988f4918513dafd` |
| `re2/re2-search.txt` | the same directory | `b6876d87b65a31a3d909f58f7100d9f7b501dfd4c79c3e6a73c50868de434c9d` |
| `re2/parse.txt` | written by `tools/parse_tests.py` from Go 1.25.0's `src/regexp/syntax/parse_test.go` | `e8c636fa6f87a8767265cd00565a53db2a990a21287c04ec78406b0e6b9f6580` |
| `fowler/*.dat` | the same Go directory: Glenn Fowler's POSIX tests, with the answers that Go changed for RE2's choice of groups (marked `RE2/Go`) | in `SHA256SUMS` |
| `rust/*.toml` | `testdata` of rust-lang/regex 1.11.1, commit `9870c06e6c772daaad7ab612faab29130753e41c`, without `fowler`, which is the same as above | in `SHA256SUMS` |

Go's files come from `https://raw.githubusercontent.com/golang/go/go1.25.0/`.

Licences: `re2/LICENSE` (BSD, Go and RE2) for `re2`; `rust/LICENSE-MIT` for `rust`. Fowler's tests
have the licence of `testregex.c`: "Permission is hereby granted, free of charge, to any person
obtaining a copy of THIS SOFTWARE FILE (the "Software"), to deal in the Software without
restriction, including without limitation the rights to use, copy, modify, merge, publish,
distribute, and/or sell copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following disclaimer: THIS SOFTWARE IS PROVIDED BY AT&T ``AS IS''
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF
MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL AT&T BE
LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING,
BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR
BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE."
