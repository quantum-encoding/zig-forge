# Fixes Log — zig_pdf_generator

## Wave 1 — 2026-04-27 — CRIT only

| ID | Status | Commit | Files | Description |
| — | NO_CRITS | — | — | No CRIT findings in audit; HIGH-tier integer-overflow chain deferred to Wave 2 |

## Wave 2 — 2026-09-04 — HIGH tier (integer-overflow chain) + #6

| ID | Status | Commit | Files | Description |
| 1 | FIXED (wave 5) | — | src/document.zig | PDF action injection via unescaped `/URI` |
| 2 | FIXED | e9e12206 | src/image.zig | PNG width/height overflow: pixel count capped at 50 MP; scanline/pixel sizing moved to u64 and range-checked before narrowing to usize (wasm32 `usize` is u32, where the products wrapped and under-sized the buffers the filter loop then walked in full) |
| 3 | FIXED | e9e12206 | src/image.zig | Chunk length bounded by subtraction (`data.len - offset - 12 < length`) instead of a sum that wraps on wasm32, plus a 16 MiB per-chunk cap |
| 4 | FIXED | e9e12206 | src/image.zig | `decodeBase64` requires a canonical length; `"="` no longer underflows `output_len` to ~0 |
| 5 | FIXED | e9e12206 | src/image.zig | Accumulated IDAT capped at 32 MiB — the zlib bomb bounded from the compressed side, as the pixel cap bounds it from the inflated side |
| 6 | FIXED | 3ce2624b | src/json.zig | `items` capped at 500 (`TooManyLineItems`), checked before any allocation |

Found while bounding the above, not in the original report — both silent, both fixed in e9e12206:

- A PNG that inflated to fewer bytes than IHDR promised left the tail of the scanline buffer uninitialised, and the filter loop read all of it — rendering heap contents into the output PDF. Now `DecompressFailed`.
- Adam7-interlaced PNGs were decoded as if their scanlines were sequential (garbage output). Now refused.

Every bound above is mutation-tested: removing it turns exactly one named test red. The base64 mutation reproduces the original integer-overflow panic.

## Wave 3 — 2026-09-26 — invoice document system (branch `pdf-sheet-styles`)

Engine bugs fixed while extending the invoice renderer to the quote / invoice /
receipt / custom × classic / squircle / glass / minimal / letterhead matrix.
Each changes output only for the payloads described; every other existing
payload renders byte-identically (checked against a 29-payload corpus rendered
by the pre-change binary).

| ID | Status | Files | Description |
|----|--------|-------|-------------|
| 7 | FIXED | src/json.zig | Absent `subtotal` / `tax_amount` / `total` rendered as `0.00` although the schema promised they are derived. Now: absent `subtotal` = sum of line totals; absent `tax_amount` = tax_rate × (subtotal + adjustments), 0 when `show_tax` is false; absent `total` = subtotal + adjustments + tax − IRPF. A present key — even an explicit `0` — is still drawn verbatim. Absent line `total` = qty × unit_price less `discount` %. |
| 8 | FIXED | src/invoice.zig | Qty printed with `{d:.0}` — `2.5` hours rendered as `2`. Now up to two decimals, trailing zeros trimmed (integers unchanged). |
| 9 | FIXED | src/invoice.zig | `notes` / `payment_terms` ignored `\n` (the raw byte went into the text run). Each paragraph now wraps separately; blank lines are kept. Long notes also page-break instead of running into the footer. |
| 10 | FIXED | src/invoice.zig | An invoice with no buyer still drew an empty `Bill To:` heading (classic) or an empty BILL TO card (squircle/glass). The block is now omitted; squircle/glass widen the FROM card across the row. |
| 11 | FIXED | src/invoice.zig | Multi-page invoices attached every link annotation (pay buttons, branding link) to page 1, at the coordinates of the last page. The renderer now advances the annotation page on each page break. Content streams are unchanged. |
| 12 | FIXED | src/invoice.zig | With `logo_inline`, the company VAT line stayed at the margin while the name and address indented past the logo. It now shares their indent. |
| 13 | FIXED | src/json.zig | A non-object entry in `items` left that array slot uninitialised, and `freeInvoiceData` then freed a garbage pointer. It now becomes an empty row. |
| 14 | CHANGED | src/invoice.zig | Quotes label their date `Valid Until:` instead of `Due Date:` (owner decision: a quote has a validity date, not a due date). `labels.due_date` or the new `due_date_label` still override it. |
| 15 | CHANGED | src/json.zig | The `receipt` preset no longer pins `theme:"classic"`; the default theme is still classic, so bare receipt payloads are unchanged, and a receipt can now take any `style`. |

Known limitation at the time (fixed in wave 4): the PNG decoder flattened
alpha onto white, so a transparent logo or signature showed a white box over
the glass wash.

## Wave 4 — 2026-09-26 — money formatting, PNG transparency

| ID | Status | Files | Description |
|----|--------|-------|-------------|
| 16 | CHANGED | src/invoice.zig, src/json.zig | Money figures group thousands: `£2,400.00` (was `£2400.00`). New `number_format: {thousands, decimal}` (default `","` / `"."`) swaps the marks for locales such as Spanish (`2.400,00`); the decimal mark also applies to quantities and percentages. One formatter (`formatMoney`) now draws every money figure; negatives put the sign before the symbol (`-£120.00`, was `£-120.00` in the classic totals). Rounding is half away from zero after settling float noise (`1.005` → `1.01`). |
| 17 | FIXED | src/image.zig, src/document.zig | Transparent PNGs were flattened onto white, leaving a white box on tinted backgrounds. RGBA, grey+alpha and palette/colour-key (`tRNS`) PNGs now embed an 8-bit `/SMask`. Opaque images (including RGBA whose alpha is all 255) embed exactly as before and reserve no extra objects. |
| 18 | FIXED | src/image.zig | The decoder refused greyscale, grey+alpha, palette and 16-bit PNGs (`UnsupportedColorType`) — common output of image optimisers. Now decoded (16-bit reduced to the high byte). The pixel cap, chunk and IDAT caps and the truncated-stream refusal from wave 2 apply unchanged, and the inflated size is capped at the 8-bit-RGBA budget so 16-bit samples cannot double it. Adam7 is still refused. |
| 19 | FIXED | src/document.zig | `object_offsets[obj_id]` was written unchecked; an object id past `MAX_OBJECTS` (4096 — reachable with ~1024 pages or images) indexed out of bounds. Now `error.TooManyObjects`. An `/SMask` alpha plane whose length disagrees with width × height is refused (`InvalidImage`). |
| 20 | FIXED | src/letter_quote.zig | A PNG watermark's decoded pixel buffer was never freed (leak per render). |
| 21 | FIXED | src/share_certificate.zig | A file-path PNG freed `image.data` directly; with an alpha plane that is a prefix of the allocation, so all callers now free `image.ownedPixels(img)`. |

Not changed (separate formatters, noted for a later pass): `clean_quote.zig`
and `letter_quote.zig` print money with a bare `{d:.2}` (no grouping, `£`
hard-coded in clean_quote). `proposal.zig`'s `formatCurrency` groups thousands
but computes pence by truncation plus 0.5, so an amount like 0.999 prints
`£0.100`.

## Wave 5 — 2026-12-23 — every audit finding checked against the code; content that went missing or came out wrong

Status of `findings.md`, checked in the code rather than from this log:

| # | Status |
|---|--------|
| 1 | FIXED. The URL was already escaped; now `javascript:`, `vbscript:`, `data:` and `file:` are refused (`UnsafeLinkUrl`), read past control characters as a browser would, and non-ASCII bytes are percent-encoded. |
| 2-5, 19 | FIXED earlier (waves 2 and 4). #4 also: a stray character or `=` in the middle of base64 decoded as zeros or left the end of the buffer uninitialised; it is `InvalidBase64`. |
| 6 | Line items capped earlier. Other arrays cost memory in proportion to the input. |
| 7 | The scanner is gone from the CLI; `getJpegDimensions` steps from segment to segment, so bytes in a comment or table are never read as the frame header. |
| 8 | FIXED. `/Info` values that are not ASCII are UTF-16BE (a title "Sánchez" read back as mojibake); a custom key is written as a proper name; CR is escaped. |
| 9, 10 | FIXED. The offset table grows; an object past the bound, an object never written and a file past 4 GB are errors. |
| 11 | FIXED earlier in `ffi.zig` (thread-local). |
| 12 | Open: the QR tables are still filled on first use without a lock. |
| 13, 14 | FIXED. The document copies link URLs; resource names are compile-time strings. |
| 15, 16, 17, 20 | As described there; no change needed. |
| 18 | `#abc` is read as a short colour (it was black). Other bad colours are still black. |

Found on the way and fixed. "Was" is what a reader of the document saw:

| Files | Was | Is |
|-------|-----|----|
| src/jv.zig, six templates | A JSON field of the wrong type in the contract, dividend voucher, stock transfer, share certificate, board resolution and presentation templates was read as another type: a crash or garbage in release builds (1,145 of 5,950 type-swapped inputs crashed the checked build) | `WrongJsonType`; the same 5,950 and 350 more crash nothing. Parse memory is freed on every error |
| src/presentation.zig | A table of more than 32 columns wrote past a stack array; a column without a width used an undefined one | Any number of columns; 150 points by default |
| src/share_certificate.zig | Nominal value £0.29 printed £0.28 and £0.001 printed £0.00; a long holder name or address replaced the certifying sentence with a stock phrase | The exact value; the full sentence |
| src/stock_transfer.zig, src/dividend_voucher.zig | Nominal value and dividend rate cut to 2 and 4 decimals | Every decimal given |
| src/types.zig, four templates | The ETH/POL/BNB payment QR overflowed above 18.44 coins, was off by some wei for amounts like 1.1, and asked for 0 when the amount was not a number | Exact wei for any amount; no amount in the URI when it is not a number |
| src/json.zig and quotes, proposals | An amount sent as the string "12.50" printed as 0; `"total": null` printed 0.00 | Read as the number; null and unreadable totals are derived |
| src/proposal.zig, clean_quote, letter_quote, invoice IRPF | Quantity 2.5 printed 2; 17.5% printed 18% | Up to two decimals |
| most templates | Text too long for its buffer printed blank, or `...:error` in a payment QR | `TextTooLong` |
| src/image.zig, src/document.zig | Greyscale and CMYK JPEGs were labelled RGB and rendered as noise | Their own colour space |
| src/document.zig | `Łukasz` printed `?ukasz`, `−5` printed `?5`, decomposed `é` printed `e?` | Nearest character (see ZIG_PDF_SCHEMA.md) |
| src/document.zig, src/presentation.zig | A presentation without `pages` (another template's JSON, say) "succeeded" with a PDF of no pages that no viewer opens | `NoPages` |
| src/document.zig | A ninth font drew in the first one; a 17th opacity or 33rd gradient reused the first | Each has its own; past 128 opacities or 1,024 gradients is an error |
| src/markdown.zig | Links past the 64th were not clickable; nested lists were flat; `2.` after a blank line printed `1.`; `2 * 3 * 4` lost its signs; `[**x**](u)` printed the asterisks; long URLs, tall rows, tall code blocks and extra cells ran off the page; tabs vanished; a quote's bar crossed the next page | All as written |
| src/docx_bridge.zig | Numbered items became bullets; cells after a merged one shifted a column; a pipe became `/`; struck text looked live; typed `*` and `[x](y)` were read as marks; pictures and links in tables were dropped | Kept |

Documents that use none of this are unchanged: every PDF with at least one page
that the repository's own inputs produce is byte-identical before and after.

Not done: ticks and other symbols outside WinAnsi print `?` in Markdown (the
proposal template draws ticks); Markdown column alignment (`---:`) is ignored;
a rotated phone photo (EXIF) is not turned; `presentation` shapes ignore
`opacity` and draw `ellipse` as a rectangle.

## Wave 6 — 2026-12-23 — unreadable amounts refused; local files can be

| Files | Was | Is |
|-------|-----|----|
| src/jv.zig, every template with amounts | An amount that is not a number ("£12", "1,234", "TBC", a placeholder left in, a list) printed 0.00, or was derived without a word; `tax_rate: "20%"` was charged at the 21% default | `UnreadableAmount`, naming the field and the value (the rule is in ZIG_PDF_SCHEMA.md, "Amounts") |
| src/proposal.zig | A chart value sent as text drew 0 | Read as the number |
| src/local_files.zig, ffi, wasm, CLI | A server could not stop a document's JSON from naming files to read | `zigpdf_refuse_local_files()`, `--no-local-files` |
| src/local_files.zig | An image path naming a pipe or a device could block the process | Only regular files are read |

Paths stay allowed by default: apps rely on them. The default is not safe for a
native server that renders JSON from others (any image the process can read can
be put in a document); such a server must call the switch.

## Wave 7 — 2026-12-23 — documents draw on small threads

| Files | Was | Is |
|-------|-----|----|
| src/document.zig, deflate_state.zig, image.zig, pdf_extract.zig; zig_docx zip_writer.zig, zip.zig | Drawing a page needed about 660 KB of stack (450 to 500 KB in archives from October 2026): the deflate state and the document's fixed tables of images, shadings and pages were locals. On an Apple secondary thread, 512 KB, the process crashed | About 116 KB. Both live on the heap |
| src/stack_tests.zig | No test drew off the main thread | Every generator draws on a 256 KB thread (768 KB in a build with safety checks) |

Archives built from commits before this one need 512 KB or more: do not call
them from a background thread.

## Wave 8 — 2026-12-24 — drawing needs about 40 KB of stack

| Files | Was | Is |
|-------|-----|----|
| src/deflate_state.zig, zig_docx deflate_state.zig, zip_writer.zig | `Compress.init` returned the deflate state by value: a frame of 99 KB in ReleaseFast, 230 KB in ReleaseSmall, 460 KB in a Debug build with LLVM | Set up in place on the heap |
| src/json.zig | `parseInvoiceFromValue` returned the invoice by value. Debug gave each `try` a copy, 578 KB in all; optimised frames were 5.5 KB (ReleaseFast) and 15.5 KB (ReleaseSmall) | It fills the caller's struct: 30 KB in Debug |
| src/ffi.zig | The archives carried std's 256 KB per-thread signal stack, for a crash handler the library never installs. glibc takes it out of the stack of every thread in a program that links the archive | Turned off |
| src/stack_tests.zig | On glibc the test's own threads lost the same 256 KB, so it crashed in Debug and could not start its thread in ReleaseFast, on Zig 0.16 and 0.17 alike | Allows for it, and gives drawing 256 KB in every build mode |

The most stack any document used, ReleaseFast: 127 KB before and about 40 KB
after on arm64; 388 KB before and 42 KB after on x86_64 glibc.
