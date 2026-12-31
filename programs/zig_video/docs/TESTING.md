# How zig_video is tested

Decoding is compared by MD5 with decoders and vectors this project did not write. All of it
passes; counts are exact.

| anchor | result | where |
|---|---|---|
| libaom v3.15.3 test vectors `av1-1-b8-*`, `av1-1-b10-*` (every vector in its list), per-frame `.md5` | 242 of 242 vectors, 611 of 611 frames | `tools/fetch_vectors.sh`, `tools/conformance.py`; 125 vectors (334 frames) in `zig build test` |
| Argon conformance suite, profile 0, `md5_ref` of each stream's whole output, all layers | 889 of 889: core 764, core_special 55, not_annexb 15, not_annexb_special 55 | `tools/argon.py` |
| streams from libaom, SVT-AV1 and rav1e with options the vectors lack, against dav1d 1.5.5 | 55 of 55 committed streams, 456 frames | in `zig build test`; `tools/cross_check.py` makes these and more |
| 28 damaged streams that libaom v3.15.3 refuses at the last unit and at no earlier one | refused at the same unit, 28 of 28 | `testdata/refused`, `tools/check_refused.py`; in `zig build test` |
| headers against ffmpeg's `trace_headers` | 120 files, 799 frame headers, 32,775 fields | `tools/check_headers.py` |
| packets against ffprobe: IVF, WebM (known and unknown sizes), Matroska, MP4 (progressive, faststart, fragmented), OBU | 117 of 117 remuxed files, 1,071 packets | `tools/check_demux.py`; 7 files in `zig build test` |
| RGB against swscale (BT.601 limited range, nearest chroma) | largest difference 1 of 255, at 8 and 10 bits | by hand, one frame each |

The 242 vectors by group: `b8-00-quantizer` 64, `b10-00-quantizer` 64, `b8-01-size` 100,
`02-allintra`, `03-sizeup`, `03-sizedown`, `04-cdfupdate`, `05-mv`, `06-mfmv`,
`16-intra_only-intrabc-extreme-dv`, `22-svc-L1T2`, `22-svc-L2T1-2`, `22-svc-L2T2-2`, and
`23-film_grain-50` and `24-monochrome` at both depths.

Outside the Main profile, Argon's profile 1 sets (4:4:4) give 855 of 855: core 731, core_special 55,
not_annexb 14, not_annexb_special 55. Of the profile 2 sets 156 of 1,012 decode; the others that were
looked at are 12-bit, which is refused, as are five of the seven `profile_switching` streams. Argon's
stress, error and large scale tile sets were not run: the mirror leaves them out.

Where a stream breaks a rule of the specification, decoders may differ. Of 153,999 units of damaged
streams, dav1d 1.5.5 and this decoder gave the same picture for 117,472 and both refused 27,504. This
one alone refused 8,907, dav1d alone 22, and 94 gave different pictures (`AUDIT.md`). One rule is not
checked: the padding bits that end a tile's data.

In one place this decoder follows libaom and dav1d and not the text of the specification:
super-resolution narrows no frame below 16 samples.

Sources:

- vectors: `https://storage.googleapis.com/aom-test-data/<name>`, checked against libaom's own
  SHA-1 list; SHA-256 of the committed ones in `testdata/libaom/SHA256SUMS`
- Argon: `https://streams.videolan.org/argon/argon.tar.zst`, 2,604,963,881 bytes, SHA-512
  `36fa7be8dd16d226...bbce3a77` as published beside it
- specification: `https://github.com/AOMediaCodec/av1-spec` commit
  `5e04f3f75e73a5898d7616c47c52f032144b8f80`; `tools/gen_tables.py` generates the tables from it

Fuzzing: `zig build test` decodes 600 damaged streams and walks 20,000 damaged containers. The `fuzz`
program (ReleaseSafe, seeds 71 to 78, four minutes each) ran 251,209 further cases on 25 Dec 2026:
189,584 temporal units decoded, 591,966 refused, no crash. Mutation tests are in `MUTATIONS.md`.

Speed, against dav1d 1.5.5 on one thread of a rented AMD EPYC 7B12 virtual machine, 25 Dec 2026: 40
pictures of 1280x720 made by SVT-AV1 (preset 6, CRF 32), ReleaseFast, best of three.

| clip | this decoder | dav1d | dav1d without its assembly |
|---|---|---|---|
| zoom and rotation, 8 bits | 0.71 s | 0.21 s | 0.64 s |
| moving pattern with noise, 8 bits | 0.52 s | 0.11 s | 0.23 s |
| zoom and rotation, 10 bits | 0.73 s | 0.24 s | 0.77 s |

ReleaseSafe takes 1.3 to 1.4 times as long. A stream with 4x2 tiles decoded at 55 pictures per second on
one thread and 125 on four.
