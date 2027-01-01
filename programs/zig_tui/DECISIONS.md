# zig_tui v1 decisions

One line each: the question, the choice, why. Written during the v1 build (zig_tui as the
zig_agent terminal frontend); the spec references are to `programs/zig_agent/spec/`.

## What was kept, fixed, reused and written

### Kept (audited, unchanged in behaviour)
- `Buffer` API, `Style`/`Color`/`Attrs`, `Rect`/`Size` geometry, themes, layouts and the whole
  widget set: they draw into the buffer and never touch the terminal, so the audit's fixes
  below are all they needed. `zigix_monitor` and `zigix_desktop` build unchanged with both
  compilers; neither needed an edit.
- `Application`'s public API (`init`, `setRenderCallback`, `setEventCallback`, `run`, `quit`,
  `redraw`, `getSize`), `Parser{}` + `feed(byte) ?Event`, `Renderer.render`/`invalidate`/
  `handleResize`, `TerminalMode`: same signatures, new insides.

### Fixed (each with a test that failed first: 53 pass, 7 fail, 1 crash before the fixes)
- `charWidth` was hand-written ranges: emoji, U+3000, Hebrew points, ZWJ were wrong. Now
  generated from Unicode 17.0.0 `EastAsianWidth.txt` + `DerivedGeneralCategory.txt`
  (`tools/gen_width.py`), cross-checked against CPython `unicodedata` 17.0.0 (299,382
  assigned code points agree); tests cite the UCD lines.
- `Buffer.writeStr` wrote a wide character half into the last column and dropped combining
  marks; `set` left orphan halves of a wide pair. Now pairs stay whole from either side,
  marks attach to their base cell, controls and format characters are dropped.
- `Buffer.fill` repaired its right edge at the wrong column (found by the renderer property).
- Parser: a lone ESC was never delivered; ESC + UTF-8 crashed; modifiers on arrows were
  lost; a newline inside a paste was Enter. Now: explicit `timeout()`, bracketed paste,
  modifiers, Alt+UTF-8, CSI u, DECRPM and CPR replies.
- Renderer: sent C0/C1 controls from cells raw (BEL, CSI as U+009B), wrote 12 bytes on an
  unchanged frame, kept a stale previous frame across a resize, used libc `write`. Now:
  `frame()` returns the minimal diff (0 bytes when nothing changed), clears only on the first
  frame, `invalidate` and resize, sends `?` for anything not printable, mode 2026 when the
  terminal has it, cursor placement.
- `Application` loop: libc `poll`/`read`/`ioctl`, POLLHUP taken for SIGWINCH, no escape
  timeout, redrew every 16 ms. Now on `Terminal` (below).

### Reused (imported as modules, never copied)
- `programs/zterm_plex` (`terminal_mux` is a link to it): its emulator is the second terminal
  in the renderer property (1,000 random screen pairs) because it is held to esctest and
  xterm's ctlseqs by its own anchors. Not reused for widths: its table is hand-rolled and
  disagrees with `EastAsianWidth.txt` (it makes U+1F321..1F32C, which are `N`, wide).
- `programs/zig_agent/conformance/scenarios/*/events*.jsonl`: embedded by `build.zig` and
  replayed by the ScriptedAgent; they are the input of every golden.

### Written
- `src/platform/platform.zig`: the one platform file (raw Linux syscalls, libSystem on macOS).
- `src/app/terminal.zig`: poll loop over stdin + wake pipe + an extra fd, escape timeout,
  SIGWINCH and timed re-measure, CPR fallback, sync-output probe.
- `src/testing/vt.zig`: strict VT interpreter for the headless suite.
- `src/agent/*`: event decoding, the AgentHost seam, ScriptedAgent, the zig_agent C ABI
  adapter, policy (matrix and argv display), transcript, composer, view, App, fixtures, the
  storage seam, goldens. `src/main.zig`: the `zig-tui` executable.

## Decisions

### Terminal and rendering
- Ambiguous-width (EAW A) characters: one column. Why: the non-CJK default of terminals and wcwidth.
- Zero-width set: gc Mn, Me, Cf (not U+00AD) and U+1160..11FF. Why: what wcwidth implementations use; Mn+W (U+302A) is 0 because it combines.
- Format characters (Cf) and variation selectors are dropped from cells, not kept as marks. Why: terminals disagree on ZWJ/VS16 cluster widths, and bidi overrides reorder what is shown (spoofing); dropping them keeps screen = cell grid.
- So `⚠️` shows as `⚠` (one column). Why: U+26A0 is EAW N; with VS16 some terminals draw two columns and the grid would drift.
- ZWJ emoji sequences show as their parts, each two columns. Why: same rule; consistent on terminals with and without ZWJ support.
- A cell keeps at most 2 combining marks. Why: covers Latin/Hebrew/Thai stacks seen in practice; more are dropped, never misplaced.
- Cell storage: `marks: [2]u21` added with a default. Why: keeps every `Cell{...}` literal in the consumers compiling.
- Renderer clears the screen only on first frame, `invalidate` (Ctrl+L) and resize. Why: a resized terminal's contents are unknown (reflow); ordinary frames must not clear.
- Synchronized output only after DECRQM 2026 answers 1, 2 or 3. Why: "where the terminal supports it"; no answer means off.
- Short gaps (≤ 3 unchanged narrow cells in the current style) are rewritten instead of a cursor move; a changed tail of ≥ 4 default blanks is one EL. Why: fewer bytes; both proved by the property test.
- Unprintable cell contents are sent as `?`. Why: the cursor must never drift and no control from content may reach the terminal.
- Resize: SIGWINCH writes to the wake pipe; size is also re-measured every 1 s (250 ms without the signal); TIOCGWINSZ, else a CPR probe. Why: on Zigix a signal does not wake poll and the ioctl may be missing.
- Escape timeout 50 ms, resolved by `Parser.timeout()` called from the loop. Why: deterministic (same bytes + same timeout calls = same keys) and long enough for a sequence split over SSH.
- LF (0x0A) stays Enter, not Ctrl+J. Why: serial consoles (Zigix) send LF for Return; newline is Alt+Enter, Shift+Enter, or a line ending in `\`.
- Mouse capture off by default in zig-tui. Why: it steals the terminal's own text selection; scrolling is PgUp/PgDn.
- No std mutex exists in both Zig 0.16 and 0.17 without an Io; the adapter's queue uses a spin lock. Why: two threads, pushes and pops of microseconds.
- File reading in `platform.readFile` with open/read syscalls. Why: `std.fs` differs between 0.16 and 0.17.

### Agent seam and behaviour
- The seam carries the spec's wire lines (`01-events.md` JSON), decoded once in `event.zig`. Why: the C ABI callback, the events file and the recordings are already that format.
- Tier names in the TUI are `ro`, `rw`, `auto`; `auto` is the spec's `yolo`. Why: the task's names; `Tier.wire()` gives the spec's.
- Default tier `rw`. Why: the matrix asks only for NeedsApproval commands there; `ro` asks for every write, `auto` for nothing.
- Cards are answered after `done awaiting_confirmation`, FIFO, each through the matrix at the moment it is answered. Why: `07` §1.9 drain order and §1.10 ("decided under the policy in force when it is answered").
- Park becomes a question to the operator. Why: the matrix's park mode exists for "a person will decide"; here one is at the keyboard.
- Switching tier while a card is asked re-decides that card at once. Why: `07` §1.10 (the TUI row: a change applies at the next decision point; cycling into the auto tier re-decides the front card).
- `decide` is part of the seam (the runtime's matrix); ScriptedAgent and the FFI adapter use `policy.zig`. Why: the C ABI exposes no matrix and the FFI engine has no tier (`07` §1.10); `policy.zig` reads the guard verdict back from the card label, and under `ro` asks rather than confirms an Allow command because the auto-safe classifier is not visible.
- Esc on an open card denies it. Why: nothing runs on an accidental key; the default button is Deny too.
- Steer: Enter while a turn runs or waits on cards. Interject: Ctrl+G while a turn runs. Why: `03` §1.6; Ctrl+G is free in the composer's emacs keys.
- Interject on a runtime without it (zig_agent v1 leaves it out) falls back to steer with a notice. Why: the operator's text is never lost.
- Steer text still queued when a turn ends (not on a card pause) is taken back into the composer. Why: `03` §1.6 take-back; otherwise it would fold silently into a later, unrelated turn.
- Client tools: zig-tui registers none; one handed out is answered with no result. Why: the runtime then returns `{"error":"no client result"}` (`07` §1.6) instead of hanging.
- Footer = the last `usage` event, per call: prompt = `context_tokens`, cached = `cache_read`, out = `call.output_tokens` (+ `reasoning_tokens` only when reported), cost = `call.cost_usd` (`est` when `cost_is_estimate`, `unpriced` when `cost_unpriced`), Σ = session `cost_usd`, ctx = `context_tokens` / window. Why: `09` §1.3's per-call/cumulative split; nothing computed that the event does not carry.
- Context window = the host's configured value, updated by `context_window` / `compaction` / `tool_results_cleared` events; ctx is omitted while unknown. Why: invent nothing; ScriptedAgent reports 200,000 (`12` §4, unknown model).
- Masked recording values (`"<MS>"`) decode as "not reported". Why: they are not numbers; nothing shows them.
- The session picker merges the storage index with `list_sessions`, most recent first; "new session" first. Why: the C ABI has no list; the host's own index is the reliable one.
- Storage seam: prompt history + session index; `MemoryStore` by default, `ZigDbStore` with `-Dzig-db=<programs/zig_db>` and `--history FILE`. Why: the app needs only "append, list"; zig_db (track 2, commit `95e265d6` on its branch) gives durability across runs without the app knowing.
- zig_db is wired by a path option, not `b.path("../zig_db")`. Why: zig_db was on another branch tonight; after both merge, `-Dzig-db=../zig_db` builds it in. Tested against that commit's tree (exported read-only): history and the session index survive a reopen (`zigdb_store.zig` test, MemStorage), and two real runs sharing a file in `$TMPDIR` recall the prompt and list the session.
- ZigDbStore keys: `h` + big-endian sequence for history, `s` + id for sessions (JSON with a recency sequence); one committed write transaction per change; reads served from a MemoryStore loaded at open. Why: ordered keys give history order for free; the seam's borrowed slices must outlive a read transaction.

### ScriptedAgent
- Recordings replay as recorded, whatever the tier (e.g. `tier_change_mid_turn` run 2 was recorded under yolo). Why: a recording is evidence; re-deriving it would invent events.
- What the runtime generates, the ScriptedAgent generates per spec: `error Cancelled.` + `done error` on cancel, `steered` at steer points, the interject's `tool_result`/`usage`/`steered`. Why: those are behaviour, not recordings; `ffi_cancel`'s last two lines are asserted equal to what cancel emits.
- Steer points: after `session` and before the first stream event after a tool round; recorded `steered` lines become steer points. Why: `03` §1.3 step 1 (top of each iteration).
- `run_command` inputs are rewritten to argv/pipeline form with the conformance README's adapter table. Why: v1's `run_command` takes argv (`11` §1.11).
- Fake session ids `00000000-0000-4000-8000-<n>` replace `<UUID_1>`. Why: fixtures use obviously fake values.
- A new turn or a decision schedules its first event from the next pump. Why: the clock read while idle is stale; without this a whole turn arrived in one frame (seen in the pty smoke run).
- Two turns are written by hand (prose + code, wide characters); their `usage` is the `plain_text` recording's line. Why: no recording has a code block or wide text; footer numbers still come from a recording.

### zig_agent adapter
- Written against the C ABI of `ffi_driver.c` (`agent_create/send/confirm/steer/cancel`, plus `agent_take_pending_steer` from `03` §1.6, as a JSON array). Why: track 1's `ffi.zig` was a stub when the adapter was written; its later `include/zig_agent.h` (commit `5ddd41d3`) has exactly these calls and semantics, and the adapter links against it unchanged.
- Linked only with `-Dzig-agent-lib=PATH`; tests link an in-tree stand-in (`ffi_test.zig`). Why: zig_tui builds and tests without the runtime; the adapter's threads, queue and pipe are still exercised.
- A call refused before any event gets a synthesized `error` + `done error`. Why: the "terminal pair" (`01` §1) keeps the frontend's turn state whole.
- End-to-end check through the real runtime: `libzig_agent.a` built from track 1's commit `5ddd41d3` (exported read-only), zig-tui linked with `-Dzig-agent-lib`, the conformance fake provider on `127.0.0.1:0` (`tools/e2e_zig_agent.py`): the `thinking` scenario's deltas and footer reach the screen; in `ffi_cancel`, Esc cancels the held stream and `Cancelled.` shows. Why: the witness asks for one scripted turn through the real runtime once its API exists.
- The FFI adapter's matrix stays host-side even with the real runtime. Why: its C ABI exposes no matrix; its Zig module has `permissions.matrix`, which a Zig-module adapter could call instead (not done: the C ABI is what the task names).

### Tests
- Goldens are text rows + one style letter per cell + legend, compared byte for byte; `-Dgolden-dump=true` + `tools/update_goldens.py` regenerate. Why: readable diffs in review; styles are part of the screen.
- Every frame of every golden test is checked against the VT (no torn cells, no wrap, no scroll, no unknown sequence). Why: a golden only checks chosen moments; the check covers every frame in between, resizes included.
- The VT takes widths from the generated table, not from the renderer's policy. Why: a policy mutation must show as a moved character.

## Start screen (1 Jan 2027)

- The executable is `zigix_agent`; the library module stays `zig_tui`.
- The Z comes from `../zui/src/z_mark.zig`, which the desktop's toolkit draws from too. Colours are
  those of the system's boot picture.
- Half blocks, not quadrants: a quadrant cell has two colours for four pixels, which loses the soft edges.
- 24-bit colour needs COLORTERM `truecolor` or `24bit`; NO_COLOR or no COLORTERM gives plain blocks;
  TERM `linux` or `dumb`, or a locale that is not UTF-8, gives ASCII.
- The light crosses once, in 0.7 s, while input already works; then nothing is redrawn. The first
  transcript entry replaces the screen.
