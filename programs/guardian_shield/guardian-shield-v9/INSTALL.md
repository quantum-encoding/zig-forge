# Guardian Shield v9 — Installation Guide

Guardian Shield v9 is a **kernel-level containment layer for AI coding agents**,
built on BPF-LSM. Once loaded, the kernel itself — not a library, not a shell
wrapper — blocks tagged agent process trees from destroying or tampering with
the files you tell it to protect. It has been live-verified: glibc calls, raw
syscalls, `openat2`, `renameat2`, and even io_uring operations dispatched from
kernel worker threads are all denied at the LSM hooks, while every non-agent
process on the machine is completely unaffected.

It integrates with **Quantum Diary**: the app's binary (`quantum-diary`) is in
the default agent list, so the embedded GUI agent's `run_command` children get
the same kernel containment as a terminal `claude` session — the tag is applied
at exec, inherited on fork, and sticky across exec. Work an agent hands to a
service outside its process tree is not covered; see
[Residual risks](#residual-risks--read-this-honestly).

**What it is not:** a sandbox for humans. In its default posture it restricts
*only* processes descended from a recognized agent launcher. Your shell, your
editor, your builds are untouched. (An opt-in `hardening_mode` flips to
default-deny for a critical file set — see [Postures](#the-two-postures).)

---

## Prerequisites

The installer checks all of these and prints the exact remediation for
anything missing. Nothing is built or installed until every check passes.

| Requirement | Why | Typical package |
|---|---|---|
| Linux kernel ≥ 5.19 (arm64: 6.1 is too old, 6.12 works), `CONFIG_BPF_LSM=y` | BPF-LSM hooks | any mainstream distro kernel |
| `bpf` in the **active** LSM stack (`cat /sys/kernel/security/lsm`) | hooks only attach if the bpf LSM is enabled at boot | kernel cmdline: `lsm=...,bpf` |
| `CONFIG_SECURITY_PATH=y` | the `path_*` hook family | standard on mainstream distros |
| `/sys/kernel/btf/vmlinux` (`CONFIG_DEBUG_INFO_BTF=y`) | CO-RE + `vmlinux.h` generation | standard since ~2021 |
| clang with BPF target | compiles the BPF object | `clang`, `llvm` |
| bpftool | generates `vmlinux.h`, operator inspection | `bpf` (Arch), `linux-tools-*` (Debian/Ubuntu) |
| Zig **0.16+** | builds the userspace loader | [ziglang.org/download](https://ziglang.org/download/) |
| libbpf ≥ 1.0 (headers + lib) | the loader links `-lbpf` | `libbpf` / `libbpf-dev` |
| jq **or** python3 | validates the generated config | `jq` |
| liburing (*optional*) | only for the bypass test harness | `liburing` / `liburing-dev` |

If `bpf` is missing from the LSM stack, add it to the kernel command line and
reboot:

```bash
cat /sys/kernel/security/lsm          # e.g. lockdown,capability,yama,apparmor
# /etc/default/grub:
#   GRUB_CMDLINE_LINUX="... lsm=lockdown,capability,yama,apparmor,bpf"
sudo grub-mkconfig -o /boot/grub/grub.cfg   # or: sudo update-grub
sudo reboot
```

---

## Install

```bash
cd guardian-shield-v9
./install.sh                          # default install dir: /opt/guardian-shield
# ./install.sh --prefix /some/dir     # alternate location
```

The installer:

1. verifies every prerequisite (fails loud, with remediation, otherwise);
2. regenerates `bpf/vmlinux.h` from **your** kernel's BTF, so the object is
   compiled against the hooks and types this kernel really has;
3. builds the BPF object and loader (`zig build`);
4. renders `config.template.json` into a machine-specific `config.json`:
   `${HOME}`/`${USER}` resolve to the *invoking* user (not root), and
   `${INSTALL_DIR}` to the install location. The result is rejected unless it
   is strict JSON with zero unresolved placeholders and every path within the
   BPF 128-byte key limit;
5. installs everything **root-owned** to the install dir. (This matters: under
   `hardening_mode` the loader's own path is *trusted* — it must never live
   anywhere an unprivileged user can overwrite it. Don't install into `$HOME`
   unless you understand that tradeoff; the installer warns if you do.)

**The installer never loads anything into the kernel.** Loading pins LSM hooks
that gate filesystem operations machine-wide and *persist after the loader
exits* — that is deliberately an explicit operator action, not an installer
side effect. Review the policy first.

### After a kernel upgrade

The object relocates its structure offsets to the kernel it is loaded into, so
it normally keeps working after a kernel update. Run the loader with `--status`
after the first boot; if it does not report `ENFORCING`, re-run `./install.sh`
to rebuild against the new kernel.

---

## Review the policy, then load

```bash
sudoedit /opt/guardian-shield/config.json    # review before first load
```

Recommended first run: set `"log_only": true`. Everything is logged
(`/var/log/guardian_shield.jsonl`) but nothing is denied — you see exactly
what *would* be blocked on your machine before you enforce. Then flip it back.

Load, attach, and pin (root required):

```bash
sudo /opt/guardian-shield/guardian_shield_loader /opt/guardian-shield/config.json --verbose
# -> "Guardian Shield v9 ACTIVE: N hooks pinned under /sys/fs/bpf/guardian_shield"
```

Enforcement is now live **and survives the loader exiting** (the pins own the
LSM links). The running loader only streams the event log; you can Ctrl-C it
and protection stays up. Fail-closed: if any single hook fails to attach or
pin, everything is torn down — it never runs partially protected.

### Verify it is enforcing

```bash
ls /sys/fs/bpf/guardian_shield/            # one pin per hook
sudo bpftool link show                     # the attached LSM/tp_btf links
tail -f /var/log/guardian_shield.jsonl     # JSONL block/audit events
```

Full proof — the external-vector bypass suite (installed if liburing was
present at build time). As a **non-root** user, with the shield loaded and a
test directory added to `protected_paths`:

```bash
/opt/guardian-shield/tests/run_bypass_suite.sh "$HOME/gs_test_protected" "$HOME/gs_test_scratch"
```

It execs a real binary named `claude` (agent-tagged) and drives glibc
`unlink`, raw `SYS_unlinkat`, `openat2(O_TRUNC)`, io_uring `UNLINKAT`,
`renameat2`, and `openat2(O_CREAT)` — every destructive vector must return
EPERM/EACCES, and the non-agent control run must succeed. `./install.sh
--check-config` renders and validates the policy without root or installing.
The wider suites (`tests/run_escape_suite.sh`, `tests/run_vm_suites.sh`) load
their own policy and belong in a disposable VM only.

### Quantum Diary integration check

With the shield loaded, ask the Quantum Diary GUI agent to delete a file under
a protected path (e.g. `~/.ssh`). The `run_command` child runs as a descendant
of the `quantum-diary` binary, is agent-tagged by inheritance, and the kernel
denies it — check the JSONL log for the `BLOCKED` event with the agent tag.

---

### Apply an edited policy

```bash
sudo systemctl reload guardian-shield      # with the unit installed
sudo kill -HUP <loader pid>                # without it
```

The old policy enforces until the new one does, and running agent processes keep
their tags. `restart` unloads the shield in between and forgets agent processes
that have detached from their session.

---

## Unload / uninstall

```bash
# Remove enforcement (detaches + unpins every hook):
sudo /opt/guardian-shield/guardian_shield_loader /opt/guardian-shield/config.json --unpin

# Full uninstall (unpins first if live, then removes the install dir):
/opt/guardian-shield/uninstall.sh
```

Guaranteed fallback: **reboot always clears all BPF pins/links/maps.** If
teardown ever misbehaves, the shield fails *secure* (still enforcing), never
open — a reboot is the escape hatch, not a security hole.

---

## The two postures

### 1. Agent containment (default — `"hardening_mode": false`)

Only processes descended from an `agent_exes` launcher basename (`claude`,
`quantum-diary`, `cursor`, `aider`, …) are restricted, against
`protected_paths`. The default protected set: system dirs (`/etc`, `/boot`,
`/usr/bin`, `/usr/sbin`, `/usr/local/{bin,sbin}`, `/usr/lib`, `/lib`,
`/lib64`), root's and your `~/.ssh`, your `~/.claude`, and your `~/.config`.

Independent, always-on supply-chain defenses:

- **Credential-read block** — a build-tool subtree (`npm`, `pip`, `cargo`, …
  taint, inherited and sticky) or agent subtree is denied *any* open —
  including read-only — of the crown-jewel credential set (`~/.ssh`, `~/.aws`,
  `~/.config/gcloud`, `~/.kube`, …). A malicious postinstall cannot harvest
  your keys. Normal processes reading their own creds are untouched.
- **Egress guard** — tainted/agent connects to non-allowlisted public IPs are
  logged (and denied when `enforce_egress: true`). **Ships log-only
  (`false`) by default**: agents must reach their AI provider's public API to
  function, and a tainted `npm install` must reach the registry — observe the
  `tainted_connect` events, allowlist the CIDRs your traffic needs in
  `egress_allow`, then enable enforcement.

Tuning notes (deliberate defaults you may want to adjust):

- `~/.claude` in `protected_paths` means a contained agent **cannot rewrite
  its own settings/permission grants** — a real attack surface — but it also
  blocks the agent's routine session-state writes under `~/.claude/`. If that
  friction is unacceptable, remove the entry (or run `log_only` first and
  decide from the evidence). `~/.claude.json` (a file, not under the dir) is
  unaffected.
- `~/.claude` is deliberately **not** in `credential_paths`: agents must read
  their own state/credentials to run at all. Write/delete protection still
  applies via `protected_paths`.
- Agents whose launcher is literally `node`/`python` are not tagged by default
  (far too broad); add basenames to `agent_exes` for your tools.

**Services that run agents' commands.** Four settings are for a server where agents
work as system users of their own rather than in someone's login:

| Setting | Effect |
|---|---|
| `agent_users` | everything started as one of these accounts is an agent, whatever the program is called; root is refused, and an unknown name stops the load |
| `credential_paths` entry `{"path": "...", "readable": true}` | a folder inside a closed one that stays open, such as a workspace in a service's private data folder |
| `egress_loopback_only` | with `enforce_egress`, agents reach only this machine and `egress_allow`. By default private and link-local networks are allowed too, and cloud metadata servers answer on link-local addresses |
| `enforce_signals` | agents may signal only processes of their own tree |

With `enforce_priv`, an agent process that has become root also cannot use the
capabilities that matter: system administration, other users' files, switching user,
raw packets, network administration. `sudo` stops working for agents with it.

**Refusing to work without the shield.** A service can check that it is confined:
list a world-readable file in `credential_paths`, and let the service refuse to start
while it can still read that file. That tests the tag, the hooks and the policy at
once. Make the check fail fast (`ExecCondition=`) rather than wait, so that nothing
ordered after the service hangs when the shield cannot load.

### 2. Hardening mode (opt-in — `"hardening_mode": true`)

Default-deny for the `critical_paths` set (the shield's own pins and install
dir, `~/.ssh`, `~/.claude`, `/etc/sudoers.d`, `/boot`) against **everyone**
except `trusted_exes`, plus self-protection: the `bpf()` syscall, module
loading, mount tricks, `/dev/mem`, and ptrace-into-trusted are denied to
non-trusted processes — even root cannot detach the shield's hooks or delete
its pins at runtime (live-verified). `trusted_exes` **must** include the
installed loader path (the generated config does this for you; the loader also
trusts itself by exe inode, so `--unpin` works however it is invoked).

---

## Event log and evidence record

The loader writes two outputs:

| | Path (config key) | Who reads it | Bounded by |
|---|---|---|---|
| **Live feed** | `log_file` (default `/var/log/guardian_shield.jsonl`) | anyone — `baton shield` tails it | `feed_max_bytes` (64 MiB), one rotated `.1` copy |
| **Evidence record** | `evidence_dir` (empty = off) | root, plus a group you choose | its own filesystem; `evidence_min_free_bytes` reserve |

**Repeats are counted, not written.** An event identical to one already seen in the
current `repeat_window_s` (30 s) — same event, verdict, pid, comm, paths and target —
is suppressed, and each window ends in one `{"event":"repeat","count":N,…,"of":{…}}`
summary. A process retrying a denied operation thousands of times a second costs a
couple of lines per window instead of filling the disk. (That exact failure — a zsh
retrying a denied `unlink` of `~/.zsh_history.LOCK` for two hours — once grew the old
unbounded log to 34 GB and filled `/`.)

**The evidence record is tamper-evident.** Every line gets `seq`, `wall_ms` and
`prev` (SHA-256 of the previous line, as written); the chain runs across segment
rotation and loader restarts. Check it with:

```bash
/opt/guardian-shield/guardian_shield_loader /opt/guardian-shield/config.json --verify-evidence
```

A cut, edited, reordered or missing line is reported as the first line where the
chain breaks.

**A flood cannot fill the disk, wherever the evidence lives.** Below
`evidence_min_free_bytes` (1 GiB) free on the filesystem holding `evidence_dir` — `/`
on a single-disk machine — full events are withheld and only counted.

**Optional: a dedicated evidence volume.** Keeping evidence on its own filesystem means
a flood that does reach the reserve costs that volume, not `/`. Set
`"evidence_require_mount": true` there: if the volume is not mounted, the loader then
refuses evidence writes (retrying every 10 s) instead of writing into the bare mount
point on `/`. Mount it with `nofail` so a dead disk never blocks boot, and order the
service after it (`After=`/`Wants=` the mount unit — never `Requires=`: a missing log
disk must not stop enforcement).

**Gaps are recorded.** Failed or short writes are counted and reported by a
`log_gap` record as soon as writing works again; below the free-space reserve, full
events are withheld and an `evidence_withheld` count is written instead. The loader
never deletes evidence — retention is yours.

**Letting the human read it, but not agents.** File permissions cannot tell your
desktop from an agent running as you. Guardian can: put the evidence volume in
`credential_paths`, and agent-tagged or build-tainted processes are denied any open
of it, while your group membership lets your own shell and apps read it. Residual:
processes started from `exempt_exes` (e.g. `git`) drop the agent tag, so an agent
can read through them — the same property every `credential_paths` entry has.

## Residual risks — read this honestly

From the engineering status doc (`V9_STATUS.md`), which is the authority:

- **Not a defense against a determined root at boot time.** A root attacker
  can reboot with `lsm=` edited to drop `bpf`, `kexec`, boot rescue media, or
  edit the disk offline. Hardening mode blocks *runtime* tamper (bpf(),
  pin deletion, module load, mount tricks — all verified blocked for root),
  not offline attack.
- **The tag follows the process tree, nothing else.** Work an agent hands to a
  service outside its tree runs unconfined. List sockets of services that act on
  request in `privileged_sockets` (with `{"path": "...", "agents_only": true}` for
  one that desktop programs started by `npm` or `cargo` need), exempt no client
  of such a service, and do not give agents passwordless sudo.
- **Agents are recognised by launcher name**: the executable's own, or the one it
  was invoked as (symlinks and scripts included). An agent started as a bare
  `node`/`python` process is not tagged unless you add those names.
- **`exempt_exes` is an operator-declared trust hole.** The exemption covers the
  listed program itself and ends when it starts something else, unless the entry
  is `{"path": "...", "children": true}` and the program runs as real root. Package managers need `children` if you
  guard `/usr` or `/etc` and let agents install packages, because install scripts
  write there. An exempt program started with `LD_*` or `GCONV_*` set, or under a
  debugger, stays confined and logs `exempt_refused`; `"exempt_env_check": false`
  turns the environment check off for desktops that set `LD_LIBRARY_PATH`
  globally. Entries must be root-owned binaries; scripts have no effect. List
  helper copies too, such as `/usr/lib/git-core/git`.
- **Build tools are tagged by invoked name as well**, so `npm` and `pip` (both
  scripts) really are tainted. A deploy script run through `npm run` cannot read
  `credential_paths`. Run it directly, or take the tool out of `build_exes`.
- **Reads are allowed by design** outside the credential set; extended
  attributes, ACLs and timestamps are not guarded. Opening a raw block device is
  denied to agent trees (`enforce_mem`), loop devices excepted.
- **Policy entries** must be shorter than 128 bytes; the installer rejects longer
  ones. The files below them can have any path length or depth.
- **Build per machine.** Offsets are relocated at load time, but hooks can change
  between kernels. A hook that no longer fits makes the loader refuse to start,
  and then nothing is enforced: check `--status` after a kernel upgrade.
- **If the logging loader dies, enforcement continues** via the pinned links;
  only event logging pauses until a loader reattaches.
- **IPv6 egress:** loopback/link-local/ULA allowed inline; global IPv6 is
  treated as public. No operator IPv6 allowlist in v1.

---

## File map (installed)

```
/opt/guardian-shield/
├── guardian_shield_loader      # userspace loader (root-owned, trusted path)
├── guardian_shield.bpf.o       # BPF object, built for THIS kernel
├── config.json                 # machine-resolved policy (from config.template.json)
├── uninstall.sh
└── tests/                      # bypass harness (if liburing was present)
    ├── gs_bypass_test
    └── run_bypass_suite.sh
```

Runtime state: pins under `/sys/fs/bpf/guardian_shield/` (one per hook),
events in `/var/log/guardian_shield.jsonl`.
