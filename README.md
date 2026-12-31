# zig-forge

146 programs and libraries, 143 core utilities, a DOOM port and an operating system, written in Zig by QUANTUM ENCODING LTD.

Each directory under `programs/` stands alone: its own build file, its own tests, and in most cases a README that says what it does, what it doesn't, and how it was checked. Take the one you need.

| Directory | Contents |
|---|---|
| [`programs/`](programs) | The 146 programs and libraries [listed below](#programs-and-libraries) |
| [`zig_core_utils/`](zig_core_utils) | `ls`, `grep`, `sed`, `tar` and [143 in all](#core-utilities) |
| [`zigix_dev/`](zigix_dev) | [Zigix](#zigix), an operating system for x86_64, ARM64 and RISC-V |
| [`zig_doom/`](zig_doom) | DOOM |

## Quick start

You need [Zig 0.17.0](https://ziglang.org/download/).

```bash
git clone https://github.com/quantum-encoding/zig-forge
cd zig-forge/programs/zigit
zig build -Doptimize=ReleaseFast     # the program is in zig-out/bin
zig build test
```

Most programs run on Linux and macOS. Those for one system only, such as `guardian_shield`, `zig_jail` and `zero_copy_net` on Linux or `zig_endpoint_sec` on macOS, say so in their README. A few need a C library, such as `libbpf` or `libdbus`.

### Use a library in your project

Zig can't fetch one directory of a repository, so add zig-forge as a submodule or a copy, and point to the library:

```zig
// build.zig.zon
.dependencies = .{
    .zig_toml = .{ .path = "zig-forge/programs/zig_toml" },
},
```

```zig
// build.zig
const toml = b.dependency("zig_toml", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zig_toml", toml.module("zig_toml"));
```

The module's name is in the `addModule` call of the library's `build.zig`. Many libraries also build as a C library.

## How far to trust it

The code ranges from audited libraries to experiments, so read a program's README before you rely on it. A small number of libraries were checked against test vectors and implementations written by others. [CLAUDE.md](CLAUDE.md#promoted-libraries) lists them with exactly what was checked. Nothing here has had an outside security audit.

## Programs and libraries

### Networking and protocols

| Program | What it does |
|---|---|
| [http_sentinel](programs/http_sentinel) | HTTP/1.1 client: streaming, server-sent events, retries, connection pool, SSRF guard |
| [http_sentinel_ffi](programs/http_sentinel_ffi) | The same idea as a blocking C library for Rust, C and Swift |
| [zig_http2](programs/zig_http2) | HTTP/2 client and server, with HPACK |
| [zig_quic](programs/zig_quic) | QUIC version 1 and HTTP/3, client and server |
| [zig_tls](programs/zig_tls) | TLS 1.3, client and server |
| [zerve](programs/zerve) | HTTP/1.1 server core: one handler function, strict parsing |
| [zig_reverse_proxy](programs/zig_reverse_proxy) | HTTP/1.1 reverse proxy with load balancing and health checks |
| [zig_websocket](programs/zig_websocket) | WebSocket frames, handshake and client |
| [zig_socket](programs/zig_socket) | TCP sockets on Linux, macOS and BSD, and a WebSocket client |
| [zig_ssh](programs/zig_ssh) | SSH 2 client and server with SFTP; `zssh`, `zscp`, `zsftp` |
| [zig_wireguard](programs/zig_wireguard) | WireGuard in userspace; `zwg` for Linux |
| [zig_noise](programs/zig_noise) | Noise Protocol handshakes NK, XX, IK and IKpsk2 |
| [zig_acme](programs/zig_acme) | TLS certificates from Let's Encrypt and other ACME authorities |
| [zig_dns_server](programs/zig_dns_server) | Authoritative DNS server over UDP, TCP and TLS, with DNSSEC keys |
| [zig_mdns](programs/zig_mdns) | Multicast DNS and service discovery; `zmdns` |
| [zig_dhcp](programs/zig_dhcp) | DHCP clients and servers for IPv4 and IPv6 |
| [zig_ipv6](programs/zig_ipv6) | IPv6 host stack for one Ethernet interface |
| [zfirewall](programs/zfirewall) | Stateful packet filter library with a rule language; `zfw` |
| [zntp](programs/zntp) | NTP client that sets a clock and keeps it right |
| [zig_mail](programs/zig_mail) | Mail: MIME, DKIM, SPF, DMARC, ARC, SMTP and IMAP; `zmail` |
| [zig_protobuf](programs/zig_protobuf) | Protocol Buffers, a `.proto` compiler and gRPC |
| [zats](programs/zats) | NATS server for one machine, with part of JetStream, and a client |
| [zig_bittorrent](programs/zig_bittorrent) | BitTorrent files and transfers, versions 1 and 2 |
| [quantum_curl](programs/quantum_curl) | Sends many HTTP requests at once, from a JSON, CSV or TSV file |
| [gcp_auth](programs/gcp_auth) | Google Cloud access tokens |
| [zig_port_scanner](programs/zig_port_scanner) | TCP port scanner |
| [zero_copy_net](programs/zero_copy_net) | TCP server and UDP sockets on io_uring, Linux only |
| [zig_dpdk](programs/zig_dpdk) | Userspace packet processing: AF_XDP and ixgbe |

### Cryptography and security

| Program | What it does |
|---|---|
| [zig-quantum-encryption](programs/zig-quantum-encryption) | Post-quantum ML-KEM-768 and ML-DSA-65 |
| [zig_age](programs/zig_age) | Files in the age encryption format |
| [zig_luks](programs/zig_luks) | LUKS2 encrypted volumes, compatible with cryptsetup; `zluks` |
| [zig_passkey](programs/zig_passkey) | Passkeys: WebAuthn for servers, CTAP 2.1 for clients |
| [zig_jwt](programs/zig_jwt) | JSON Web Tokens with HS256, HS384 and HS512 |
| [zig_token_service](programs/zig_token_service) | Issues, verifies and revokes JWTs |
| [zig_base58](programs/zig_base58) | Base58 and Base58Check |
| [simd_crypto_ffi](programs/simd_crypto_ffi) | Bitcoin wallet core as a C library: BIP32/39, SegWit signing, SPV proofs |
| [electrum_ffi](programs/electrum_ffi) | Electrum protocol helpers as a C library |
| [zig_voidnote_keys](programs/zig_voidnote_keys) | API keys and HMAC-SHA256 as WebAssembly |
| [quantum_seed_vault](programs/quantum_seed_vault) | Seed backup by Shamir secret sharing, on a Raspberry Pi Zero |
| [guardian_shield](programs/guardian_shield) | Keeps AI coding agents away from files you name, enforced by the Linux kernel |
| [zig_jail](programs/zig_jail) | Runs a Linux program with fewer rights |
| [zig_endpoint_sec](programs/zig_endpoint_sec) | Apple EndpointSecurity client |
| [zig_secret_scanner](programs/zig_secret_scanner) | Finds leaked credentials in source code |

### Data formats

| Program | What it does |
|---|---|
| [zig_toml](programs/zig_toml) | TOML 1.0.0 parser |
| [zig_csv2json](programs/zig_csv2json) | CSV, TSV and key-value text to JSON |
| [zig_msgpack](programs/zig_msgpack) | MessagePack encoder and decoder |
| [zig_parquet](programs/zig_parquet) | Apache Parquet and Arrow IPC; `zparquet` |
| [zig_markdown](programs/zig_markdown) | CommonMark and GitHub tables; `zmarkdown` |
| [zig_docx](programs/zig_docx) | Word documents to and from Markdown |
| [zig_xlsx](programs/zig_xlsx) | Excel workbooks to JSON |
| [zig_archive](programs/zig_archive) | tar, cpio and ZIP; `zarchive` |
| [zig_inflate](programs/zig_inflate) | gzip, zlib and deflate decoding with limits |
| [zig_zstd](programs/zig_zstd) | Zstandard encoder and decoder, and xz decoding |
| [zig_delta](programs/zig_delta) | Binary patches, bsdiff patches and three-way merges |
| [zig_regex](programs/zig_regex) | Regular expressions in linear time, with RE2's syntax; `zrx` |
| [zig_uuid](programs/zig_uuid) | UUID versions 1, 3, 4, 5 and 7 |
| [zig_humanize](programs/zig_humanize) | Sizes, durations and numbers as people read them |
| [zig_legend](programs/zig_legend) | Text templates with values chosen by scenario |

### Databases and search

| Program | What it does |
|---|---|
| [zig_db](programs/zig_db) | Embedded key-value database: one file, copy-on-write B+tree, snapshots |
| [zig_sql](programs/zig_sql) | Embedded SQL database on top of zig_db |
| [zig_search](programs/zig_search) | Full-text and vector search in a zig_db file; `zsearch` |
| [distributed_kv](programs/distributed_kv) | Key-value store on up to 15 machines, with Raft |
| [timeseries_db](programs/timeseries_db) | Columnar storage for candlestick market data |
| [zig_bloom](programs/zig_bloom) | Bloom filters, Count-Min Sketch and HyperLogLog |

### Images, documents and media

| Program | What it does |
|---|---|
| [zig_image](programs/zig_image) | PNG, JPEG, GIF, WebP and AVIF decoding; PNG, JPEG and WebP encoding |
| [zig_video](programs/zig_video) | AV1 decoder |
| [zig_svg](programs/zig_svg) | SVG renderer; `zsvg` |
| [zfont](programs/zfont) | TrueType fonts |
| [zig_shape](programs/zig_shape) | Text shaping: Arabic, Indic, Thai, Khmer and more, both directions |
| [zraster](programs/zraster) | 2D renderer |
| [zig_charts](programs/zig_charts) | SVG charts, native and WebAssembly |
| [zig-qrcode](programs/zig-qrcode) | QR code generator |
| [zig_pdf_engine](programs/zig_pdf_engine) | PDF parsing, rendering and editing |
| [zig_pdf_generator](programs/zig_pdf_generator) | PDF invoices, contracts, reports and presentations |
| [audio_forge](programs/audio_forge) | WAV player for the Linux command line |
| [graphics_lab](programs/graphics_lab) | Path tracer, fluid, software 3D and slime mould demos |

### Desktop, windows and games

| Program | What it does |
|---|---|
| [zwin](programs/zwin) | Opens a window and handles input on macOS |
| [zui](programs/zui) | Widget toolkit |
| [zplay](programs/zplay) | Small 3D game engine |
| [zbrowse](programs/zbrowse) | Small web browser; its window shows pages without running their JavaScript |
| [zedit](programs/zedit) | Terminal text editor |
| [zig_tui](programs/zig_tui) | Terminal interface framework |
| [zterm_plex](programs/zterm_plex) | Terminal multiplexer engine |
| [zterm_ui](programs/zterm_ui) | A terminal as a window |
| [zfiles_ui](programs/zfiles_ui) | A file browser as a window |
| [zmonitor_ui](programs/zmonitor_ui) | A system monitor as a window |
| [zsettings_ui](programs/zsettings_ui) | The settings as a window |
| [zwp](programs/zwp) | Zigix window protocol |
| [zcomp](programs/zcomp) | Core of the Zigix compositor |
| [zig_flight](programs/zig_flight) | Avionics display for X-Plane 12 |
| [zig_chaos_rocket](programs/zig_chaos_rocket) | Rocket launch simulator that injects faults |

### AI

| Program | What it does |
|---|---|
| [zig_ai](programs/zig_ai) | Command line and library for text, image, video, music and speech models |
| [zig_agent](programs/zig_agent) | Agent runtime with tools, permissions and a session log |
| [qai_chat](programs/qai_chat) | Terminal chat client and agent for several providers |
| [zig_ai_server](programs/zig_ai_server) | AI gateway server |
| [zig_inference](programs/zig_inference) | Runs language, speech and picture models on the processor |
| [claude-shepherd](programs/claude-shepherd) | Lists the Claude Code sessions on a Linux machine |
| [cognitive_telemetry_kit](programs/cognitive_telemetry_kit) | Records what a coding agent does in a repository |
| [duck_agent_scribe](programs/duck_agent_scribe) | Keeps a record of the coding agents you start |
| [duck_cache_scribe](programs/duck_cache_scribe) | Commits what changes in a Git repository by itself, and pushes |

### Languages and developer tools

| Program | What it does |
|---|---|
| [zig_js](programs/zig_js) | ECMAScript 2023 engine without a JIT |
| [wasm_runtime](programs/wasm_runtime) | WebAssembly 2.0 interpreter |
| [zig_ebpf](programs/zig_ebpf) | Writes, checks, runs and loads eBPF programs |
| [zigit](programs/zigit) | Git, compatible with existing repositories |
| [zmake](programs/zmake) | POSIX and GNU make |
| [zdbg](programs/zdbg) | Debugger, symbol lookup and system call tracer |
| [zig_lens](programs/zig_lens) | Structure and dependency reports for source code |
| [zig_sat](programs/zig_sat) | SAT solver with proofs; `zsat` |
| [zig2asm](programs/zig2asm) | Assembly or LLVM IR from a Zig file |
| [zig-ingest](programs/zig-ingest) | Loads the call graph of Zig code into SurrealDB |
| [zig-code-query-native](programs/zig-code-query-native) | Queries that call graph |

### Systems and operations

| Program | What it does |
|---|---|
| [zfsck](programs/zfsck) | Makes, checks and repairs ext2, ext3 and ext4 |
| [zig_acpi](programs/zig_acpi) | ACPI bytecode (AML): a machine's tables and the names in them; `acpi` |
| [zig_fs_image](programs/zig_fs_image) | FAT, exFAT, SquashFS and ISO 9660 images; `zfsimg` |
| [zig_usb](programs/zig_usb) | USB host stack for xHCI controllers |
| [zig_vmm](programs/zig_vmm) | Virtual machines on KVM and Apple's Hypervisor; `zvmm` |
| [zpkg](programs/zpkg) | Signed packages and system updates for Zigix |
| [zigix-shell](programs/zigix-shell) | POSIX shell |
| [zlogd](programs/zlogd) | System log service; `zlog` |
| [zdedupe](programs/zdedupe) | Finds duplicate files and folders |
| [zig-trash](programs/zig-trash) | Moves files to the trash instead of deleting them |
| [zig_cron](programs/zig_cron) | Runs commands at intervals |
| [zig_watch](programs/zig_watch) | Runs a command when files change |
| [zig_metrics](programs/zig_metrics) | Prometheus metrics |
| [zig_ratelimit](programs/zig_ratelimit) | Rate limiting algorithms |
| [chronos_engine](programs/chronos_engine) | Timestamps for work shared by several agents |
| [zig_darwin_kit](programs/zig_darwin_kit) | Helpers for calling Apple's C frameworks |
| [zigix_desktop](programs/zigix_desktop) | Terminal desktop for Zigix and Linux |
| [zigix_monitor](programs/zigix_monitor) | Terminal system monitor |

### Concurrency, memory and hardware

| Program | What it does |
|---|---|
| [async_scheduler](programs/async_scheduler) | Work-stealing task scheduler |
| [lockfree_queue](programs/lockfree_queue) | Lock-free queues |
| [memory_pool](programs/memory_pool) | Fixed-time allocators |
| [zig_hal](programs/zig_hal) | Register access for microcontrollers |
| [register_forge](programs/register_forge) | Zig register definitions from ARM SVD files |
| [zig_silicon](programs/zig_silicon) | SVG diagrams of hardware registers |

### Finance, mining and research

| Program | What it does |
|---|---|
| [financial_engine](programs/financial_engine) | Parts of a trading system; experimental |
| [market_data_parser](programs/market_data_parser) | Parser for exchange market data |
| [stratum_engine_claude](programs/stratum_engine_claude) | Stratum client that hashes on the CPU, to learn from; it cannot mine |
| [stratum_engine_grok](programs/stratum_engine_grok) | Stratum client on io_uring, Linux only |
| [mempool_sniffer](programs/mempool_sniffer) | C library that reports the unconfirmed transactions a Bitcoin node announces |
| [hydra](programs/hydra) | Searches a range of numbers for one with a given hash, on an NVIDIA GPU |
| [variable_tester](programs/variable_tester) | Tries many inputs against one test function, on one or several machines |

### Unfinished

| Program | What it does |
|---|---|
| [warp_gate](programs/warp_gate) | Peer-to-peer file transfer; sending and receiving are switched off until its key exchange is written |
| [jesternet-server](programs/jesternet-server) | The server of Jesternet |
| [zigix_chat](programs/zigix_chat) | Small web server with a chat page for Claude |
| [zigix_tsdb](programs/zigix_tsdb) | Keeps the last 10,000 chat measurements in memory, for zigix_chat |

## Core utilities

<details>
<summary>All 143 utilities</summary>

`zarch` `zawk` `zb2sum` `zbase32` `zbase64` `zbasename` `zbasenc` `zbench` `zcat` `zchcon` `zchgrp` `zchmod` `zchown` `zchroot` `zcksum` `zclip` `zcomm` `zcp` `zcsplit` `zcurl` `zcut` `zdate` `zdd` `zdf` `zdiff` `zdir` `zdircolors` `zdirname` `zdmesg` `zdu` `zecho` `zenv` `zexpand` `zexpr` `zfactor` `zfalse` `zfind` `zfmt` `zfold` `zfree` `zgrep` `zgroupadd` `zgroups` `zgzip` `zhashsum` `zhead` `zhostid` `zhostname` `zid` `zinstall` `zjoin` `zjq` `zkill` `zless` `zlink` `zln` `zlogname` `zls` `zmd5sum` `zmkdir` `zmkfifo` `zmknod` `zmktemp` `zmore` `zmount` `zmv` `znice` `znl` `znohup` `znproc` `znumfmt` `zod` `zpaste` `zpatch` `zpathchk` `zpgrep` `zping` `zpinky` `zpkill` `zpr` `zprintenv` `zprintf` `zps` `zptx` `zpwd` `zreadlink` `zrealpath` `zregex` `zrm` `zrmdir` `zruncon` `zsed` `zseq` `zsha1sum` `zsha256sum` `zsha512sum` `zshred` `zshuf` `zsleep` `zsort` `zsplit` `zsss` `zstat` `zstdbuf` `zstty` `zsudo` `zsum` `zsync` `zsys` `ztac` `ztail` `ztar` `ztee` `ztest` `ztime` `ztimeout` `ztouch` `ztr` `ztree` `ztrue` `ztruncate` `ztsort` `ztty` `zumount` `zuname` `zunexpand` `zuniq` `zunlink` `zunzip` `zuptime` `zuseradd` `zuserdel` `zusermod` `zusers` `zvdir` `zwc` `zwho` `zwhoami` `zxargs` `zxz` `zyes` `zzip` `zzstd`

</details>

136 of them are compared case by case with the GNU tools, or the usual Linux tool of that name, on x86_64 and ARM64 Linux; the other seven are not compared. [status.json](zig_core_utils/status.json) has the result and the known gaps of each one. The [README](zig_core_utils/README.md) says how to build them as static Linux programs, and which old builds can lose files.

## Zigix

An operating system written in Zig that runs Linux programs. It has its own kernel, filesystems, network stack and shell, and many of the programs above are parts of it. Development goes on in a separate repository; [`zigix_dev/`](zigix_dev) is a copy that is updated from time to time.

## Contributing

- Coding rules, known pitfalls of Zig 0.17 and the audit process: [CLAUDE.md](CLAUDE.md)
- Static libraries that other projects link: [`libs.toml`](libs.toml), built by `scripts/build-consumed-libs.sh` with the patched Zig that `scripts/patch-zig-0.17.sh` installs
- New program: add it to the tables above, then run `scripts/check-readme.sh`

## License

MIT, unless a program has a license file of its own or its sources name another license. [`zig_doom/`](zig_doom) is translated from id Software's DOOM source and is under GPL-2.0.

Copyright 2025-2026 QUANTUM ENCODING LTD · [quantumencoding.io](https://quantumencoding.io) · info@quantumencoding.io
