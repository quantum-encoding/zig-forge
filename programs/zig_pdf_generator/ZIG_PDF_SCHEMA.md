# Zig PDF Generator — canonical JSON schema reference

This is the **authoritative schema** for every JSON payload the Zig PDF
generator accepts. It is the contract that binds:

- the Zig template renderers (source of truth — if a parser and this doc
  disagree, the parser wins and this doc is stale — open an issue)
- the Tauri app's Rust serializers (`src-tauri/src/*_serializer.rs`)
- the Tauri app's Svelte quote builder (`buildPayload()` et al.)
- the Next.js integration TypeScript types (`integrations/nextjs/types.ts`)
- any other downstream consumer of `libzigpdf`

**When the engine changes**, update this file first. When the serializers
or the Svelte builder gain new inputs, cross-check here before adding
fields — if the engine already accepts it, you don't need to extend the
Zig side.

## Scope

Four templates are in active use as of 2026-04-23, plus one legacy:

| Template name (FFI)   | Zig module           | Visual style                                     |
|-----------------------|----------------------|--------------------------------------------------|
| `invoice`             | `invoice.zig`        | Standard invoice/quote with full branding        |
| `clean_quote`         | `clean_quote.zig`    | Minimalist consultant QUOTE/INVOICE/HND/INS      |
| `letter_quote`        | `letter_quote.zig`   | Premium letter-format (Montserrat, gold hairlines)|
| `presentation`        | `presentation.zig`   | Freeform canvas; positioned elements             |
| `proposal_legacy`     | `proposal.zig`       | Branded pitch-deck with metrics/charts (legacy)  |

### Routing note — presentation (formerly `"proposal"`)

The canvas-style renderer lives at `presentation.zig`. In older code it
was exposed under the template name **`"proposal"`**, which was
actively misleading because that name suggests it routes to
`proposal.zig` (legacy branded pitch-deck) when in fact it routes to
`presentation.zig`. The name was corrected to **`"presentation"`** in
the `invoiceData.templateData` discriminated-union refactor — look for
commits around that work if you're bisecting old behaviour.

Callers using the bare string `"proposal"` as a template identifier no
longer resolve. A one-line SQLite migration rewrites any saved
`settings.pdf_template = 'proposal'` to `'presentation'` at app
startup; the Svelte draft-restore path does the same for in-flight
sessionStorage drafts.

The actual legacy branded pitch-deck (`proposal.zig`) is reachable only
via the `"proposal_legacy"` template name or the `--proposal` CLI flag.
If you're working on what the app labels "Presentation", you want the
`presentation` schema below, not `proposal_legacy`.

## Conventions

- **Required?** "Yes" means the renderer errors or produces degraded
  output when the field is absent. "No" means the renderer defines a
  clean fallback (listed in the next column).
- **Type**: `string`, `number` (f64), `bool`, `array<T>`, `object`,
  `hex_color` (`#RRGGBB`), `data_url` (`data:image/…;base64,…` or a raw
  base64 string the renderer auto-wraps), `enum("a"|"b")`.
- **Fallback**: what happens when the key is absent, empty, or the wrong
  type. Most parsers use `dupeStr(key, default)` or `getFloat(key)` so
  missing-vs-empty string behaves the same.
- **UI gap** (per-template): fields the engine accepts but the Svelte
  builder, Rust serializer, or both currently do not author. These are
  candidates for the next UI expansion.

---

## Template: `invoice`

Standard invoice/quote renderer. Full branding (logo + company header +
client block + itemised table + totals + QR + payment button + footer).
Supports VeriFactu/CIS/crypto-receipt modes via optional fields.

**Entry point**: `zigpdf_generate_invoice(json, out_len)` → bytes, or
`zigpdf_generate_invoice_to_file(json, path)`.

### Top-level fields

| Field                          | Type                             | Required? | Fallback                          | Notes                                                                        |
|--------------------------------|----------------------------------|-----------|-----------------------------------|------------------------------------------------------------------------------|
| `preset`                       | `enum("quote"\|"invoice"\|"receipt"\|"custom"\|"classic"\|"squircle"\|"glass"\|"minimal"\|"letterhead")` | No | none (no defaults changed) | One-word shorthand for a set of house defaults; see **`preset`** below. Read before every other field; any explicit key still overrides it. An unrecognised value is an error, not a silent fallback |
| `document_type`                | `enum("invoice"\|"quote"\|"receipt"\|"custom")` | No   | `"invoice"`                       | Sets the title word (INVOICE / QUOTE / RECEIPT / DOCUMENT), the number label (`Invoice #:` / `Quote #:` / `Receipt #:` / `Reference:`) and, for a quote, the `Valid Until:` due-date label. `"receipt"` also defaults `show_tax` to `false`; `"quote"`/`"receipt"` default `show_bank_details` to `false` |
| `title`                        | string                           | No        | derived from `document_type`      | Overrides the big title word, so one template can serve statements, credit notes, purchase orders. Drawn verbatim (no upper-casing) |
| `number_label`                 | string                           | No        | derived from `document_type`      | Overrides the reference label (`Invoice #:` / `Quote #:` / `Receipt #:`) |
| `company_name`                 | string                           | No        | `""`                              | Header + footer                                                              |
| `company_address`              | string                           | No        | `""`                              | One line per `\n`; without a newline, split at `", "`                        |
| `company_vat`                  | string                           | No        | `""`                              | Tax/VAT ID; informational                                                    |
| `company_logo_base64`          | data_url                         | No        | none                              | Rendered top-left when present. PNG transparency is kept (alpha channel, grey+alpha, palette/colour-key tRNS → a PDF soft mask), so a cut-out logo sits cleanly on the glass wash; fully opaque PNGs embed exactly as before |
| `logo_required`                | bool                             | No        | `false`                           | `true` = no PDF when the logo is missing or cannot be read; the error says which. `false` = the PDF is made without it, with a warning. Also read by the proposal, clean quote and share certificate; a contract draws no logo and refuses it |
| `client_name`                  | string                           | No        | `""`                              | Recipient block                                                              |
| `client_address`               | string                           | No        | `""`                              | Displayed above items                                                        |
| `client_vat`                   | string                           | No        | `""`                              | Client tax ID; informational                                                 |
| `invoice_number`               | string                           | No        | `""`                              | Reference (e.g. `INV-2025-001`, `Q-2026-001`)                                |
| `invoice_date`                 | string                           | No        | `""`                              | Free-form date; not parsed                                                   |
| `due_date`                     | string                           | No        | `""`                              | Free-form date; not parsed. A quote's validity date                          |
| `due_date_label`               | string                           | No        | `"Valid Until:"` for a quote whose `labels.due_date` is untouched; else `labels.due_date` | Label drawn beside `due_date` |
| `show_client`                  | bool                             | No        | `true`                            | `false` hides the buyer block. When `client_name`, `client_address` and `client_vat` are all empty the block is omitted regardless: classic drops `Bill To:`, squircle/glass widen the FROM card across the row, minimal/letterhead leave the column out |
| `show_qty_columns`             | bool                             | No        | `true`                            | `false`: Description \| Amount only (Qty and Unit Price hidden; header `labels.amount`) |
| `adjustments`                  | array of `{label, amount}`       | No        | `[]`                              | Rows between Subtotal and Tax (Shipping, Deposit, credits — negative amounts print `-£x`). Part of the taxable base when tax is derived. Shown with a Subtotal row even when `show_tax:false`. Capped at **50** (`TooManyAdjustments`) |
| `amount_paid`                  | number                           | No        | none                              | Adds `Amount Paid:` and `Balance Due:` (= `total − amount_paid`, floored at 0) rows after the TOTAL |
| `payment_date`, `payment_method` | string                         | No        | `""`                              | Annotate the Amount Paid row (`12 Sep 2026 · Card`); the minimal style leads a buyer-less receipt with them |
| `paid_stamp`                   | bool                             | No        | auto                              | PAID IN FULL mark beside the TOTAL. Auto: on when `document_type:"receipt"`, `amount_paid` is set and the balance is 0 |
| `payment_summary`              | `{title?, rows: [{label, amount, bold?}]}` | No | none                         | Display-only block of labelled amounts after the totals, before the bank details and notes (stage payments). `rows` 1–12 (`TooManyPaymentSummaryRows` past 12, `InvalidPaymentSummary` for a wrong shape); labels wrap in the totals' label column, amounts right-aligned in their money column. Never changes subtotal, tax, total or balance. See JSON_GUIDE.md |
| `pay_now_url`                  | string                           | No        | none                              | Pay-now button under the TOTAL / Balance Due, filled with `primary_color` (rounded in squircle/glass, square otherwise), with a link annotation over it and the URL printed beneath (shortened with `...` when too long). Only absolute `http://`/`https://` URLs are honoured; anything else draws nothing. Not drawn on quotes, under a PAID IN FULL mark, or when nothing is owed |
| `pay_now_label`                | string                           | No        | `"Pay now"`                       | Button text |
| `pay_now_note`                 | string                           | No        | none                              | Small line under the button, e.g. `"Card, Apple Pay, Google Pay"` |
| `bank_details`                 | `{account_name, bank_name, sort_code, account_number, iban, bic, reference}` | No | `{}` | Structured bank-transfer block (text, only non-empty rows; `swift` is an alias of `bic`). Drawn beside the totals when it fits, else after the notes. Independent of the image-only `qr_mode:"bank_details"` |
| `show_bank_details`            | bool                             | No        | `true`; `false` for a quote or receipt (document type or preset) | Toggle for the `bank_details` block |
| `show_signature`               | bool                             | No        | `false`                           | Signature block: `labels.signature` heading, signature line, name, title. Sits right of the notes when that column is free |
| `signature_name`, `signature_title` | string                      | No        | `""`                              | Printed under the signature line                                             |
| `signature_image_base64`       | data_url                         | No        | none                              | Signature image on the line (fit to 170×40pt; PNG transparency kept as a soft mask) |
| `subject`                      | string                           | No        | `""`                              | Subject line under the title — `minimal` and `letterhead` styles only; letterhead prefixes `labels.subject_prefix` |
| `style`                        | same values as `theme`           | No        | —                                 | Synonym of `theme`; wins when both are present |
| `display_mode`                 | `enum("itemized"\|"blackbox")`   | No        | `"itemized"`                      | `blackbox` collapses items into one summary line using `blackbox_description` |
| `items`                        | array<LineItem>                  | No        | `[]`                              | See **LineItem**. Capped at **500** entries — more is refused with `TooManyLineItems` before anything is allocated |
| `blackbox_description`         | string                           | No        | `""`                              | One-line summary used when `display_mode="blackbox"`                         |
| `subtotal`                     | number                           | No        | derived                           | Pre-tax total. Absent → sum of the line totals. A present key (even `0`) is drawn verbatim |
| `tax_rate`                     | number                           | No        | `0.21`                            | Fraction (`0.0`–`1.0`); 21% default                                          |
| `tax_amount`                   | number                           | No        | derived                           | Absent → `(subtotal + Σadjustments) × tax_rate`, rounded to cents; `0` when `show_tax` is false. When items carry `tax_rate` and resolve to more than one rate: the sum of the per-rate taxes (see **Per-line tax rates**) |
| `total`                        | number                           | No        | derived                           | Absent → `subtotal + Σadjustments + tax_amount − |irpf_amount|`, rounded to cents |
| `currency_symbol`              | string                           | No        | `""`                              | Prepended to every money figure (e.g. `"£"`, `"€"`), after the minus sign (`-£120.00`). Empty renders bare numbers |
| `number_format`                | `{thousands, decimal}`           | No        | `{"thousands": ",", "decimal": "."}` | Digit grouping and decimal mark for every money figure (`£1,234.50`); `decimal` also applies to quantities and percentages (`2,5 hrs`, `12,5%`). Spanish/German: `{"thousands": ".", "decimal": ","}` → `2.400,00`. `thousands: ""` disables grouping; each value is at most 4 bytes (longer, non-string or an empty `decimal` keeps the default). Nothing switches convention implicitly. Money rounds half away from zero (`1.005` → `1.01`); figures ≥ 1e11 print ungrouped |
| `show_tax`                     | bool                             | No        | `true`; `false` for `document_type:"receipt"` or `preset:"receipt"` | VAT/tax toggle. When `false`, the **Subtotal** and **Tax** rows are suppressed and only the **TOTAL** bar is drawn — use for a business that is not VAT-registered. Alias: `show_vat` |
| `notes`                        | string                           | No        | `""`                              | Free-form text block below items                                             |
| `payment_terms`                | string                           | No        | `""`                              | Separate from notes — specifically payment terms                             |
| `primary_color`                | hex_color                        | No        | `#b39a7d`                         | Accents, hairlines, headers                                                  |
| `secondary_color`              | hex_color                        | No        | `#2c3e50`                         | Secondary accent; rarely visible in invoice                                  |
| `title_color`                  | hex_color                        | No        | inherits `primary_color`          | Document-type word (INVOICE / QUOTE / RECEIPT)                              |
| `company_name_color`           | hex_color                        | No        | `#1a1a1a`                         | Company-name text                                                            |
| `font_family`                  | `enum("Helvetica"\|"Times-Roman"\|"Courier")` | No | `"Helvetica"`                 | Values not in the enum fall back to Helvetica                                |
| `template_style`               | `enum("professional"\|"modern"\|"classic"\|"creative")` | No | `"professional"` | Cosmetic variation; `professional` is the only one rendered today            |
| `table_style`                  | `enum("bands"\|"boxes"\|"minimal")` | No | `"bands"`              | Line-item table look: `bands` = alternating row fill (original); `boxes` = bordered header + per-row borders (Spanish-invoice grid); `minimal` = no fills, one rule under the header |
| `theme`                        | `enum("classic"\|"squircle"\|"glass"\|"minimal"\|"letterhead")` | No | `"classic"`                | Whole-document treatment. `classic` = the original flat layout. `squircle` = rounded FROM / BILL TO cards, rounded table container with an accent header band, hairline row separators, rounded TOTAL chip. `glass` = squircle's geometry rendered as translucent panels with hairline borders and a top-edge sheen over a soft vertical wash of `primary_color`. `minimal` = typography-led: no bands or cards, hairline rules, right-aligned figures, small-caps headings, generous margins, one accent from `primary_color`, logo fitted at its natural aspect. `letterhead` = formal letter: logo/name over a double rule with the sender block on the right, recipient address block and a Date / number / due block, the title and optional `subject`, then a compact table and a double-ruled TOTAL. `minimal`/`letterhead` print "Page n of N" on multi-page documents and ignore `logo_x`/`logo_y`/`logo_width`/`logo_height`/`logo_inline`. All but `classic` override `table_style`'s row treatment; every other field still applies |
| `irpf_rate`                    | number                           | No        | `0`                               | IRPF retention fraction (e.g. `0.15` → "IRPF (15%)"). `0` hides the row. Spanish freelancer invoices |
| `irpf_amount`                  | number                           | No        | `0`                               | Absolute IRPF amount withheld; shown as a negative row beneath Tax (caller computes it) |
| `logo_x`, `logo_y`             | number                           | No        | `40`, `750`                       | Logo position (points, PDF coord system)                                      |
| `logo_width`, `logo_height`    | number                           | No        | `80`, `50`                        | Logo dimensions (points)                                                     |
| `logo_inline`                  | bool                             | No        | `false`                           | Draw the logo as a square lockup immediately left of the company name (name + address indent past it), using `logo_width` as the square side — instead of at the absolute `logo_x`/`logo_y` |
| `logo_banner`                  | bool                             | No        | `false`                           | The logo **is** the identity block: drawn at its natural aspect (`logo_width` x `logo_height`) top-left, and the company-name text is suppressed (the banner normally contains it). Wins over `logo_inline` |
| `logo_link_url`                | string                           | No        | none                              | Makes the drawn logo clickable — a PDF link annotation over its bounds |
| `show_branding`                | bool                             | No        | `true`; `false` for `preset:"receipt"` / `preset:"minimal"` | "Generated by Quantify" footer link                                     |
| `branding_url`                 | string                           | No        | canonical marketing URL           | Destination for the footer link                                              |
| `payment_button_url`           | string                           | No        | none                              | When set, renders a clickable PDF button with a link annotation              |
| `payment_button_label`         | string                           | No        | `"Pay Now"`                       | Button text                                                                  |
| `payment_button_color`         | hex_color                        | No        | `#635BFF`                         | Button fill (Stripe purple default)                                          |
| `payment_button_text_color`    | hex_color                        | No        | `#FFFFFF`                         | Button text colour                                                           |
| `payment_buttons`              | array of `{label,url,color,text_color}` | No | `[]`                       | Multiple pay buttons (e.g. Stripe + PayPal), each a clickable link. Takes precedence over the single `payment_button_*` fields; when empty, those are used (back-compat) |
| `qr_mode`                      | `enum("none"\|"verifactu"\|"payment_link"\|"bank_details"\|"verification"\|"crypto")` | No | `"none"` | Determines QR placement and label. `"payment"` is an alias for `"payment_link"`, `"bank"` for `"bank_details"`, `"verify"` for `"verification"`, `"cryptocurrency"` for `"crypto"`. **Only `"crypto"` draws its own QR** (rendered natively from `crypto_wallet` + `crypto_amount`); every other mode renders the image you supply in `qr_base64` and draws nothing if it is absent |
| `qr_base64`                    | data_url                         | No        | none                              | QR image to render when `qr_mode != "none"`                                  |
| `qr_label`                     | string                           | No        | derived from `qr_mode`            | Caption text under the QR                                                    |
| `verifactu_qr_base64`          | data_url                         | No        | none                              | **Legacy**; auto-promotes to `qr_base64` + `qr_mode="verifactu"`              |
| `verifactu_hash`               | string                           | No        | none                              | Spanish e-invoice hash (huella)                                              |
| `verifactu_series`             | string                           | No        | none                              | Invoice series code                                                          |
| `verifactu_nif`                | string                           | No        | none                              | Tax ID (NIF) for VeriFactu                                                   |
| `verifactu_timestamp`          | string                           | No        | none                              | Hash chain timestamp                                                         |
| `crypto_wallet`                | string                           | No        | none                              | Recipient wallet address (triggers crypto-receipt layout)                    |
| `crypto_network`               | string                           | No        | `"bitcoin"`                       | `bitcoin`, `ethereum`, `solana`, `polygon`, `litecoin`, `dogecoin`, `cardano`, etc. |
| `crypto_amount`                | number                           | No        | none                              | Optional exact amount to request                                             |
| `crypto_sender_wallet`         | string                           | No        | none                              | Sender wallet (for receipts/confirmations)                                   |
| `show_crypto_identicons`       | bool                             | No        | `false`                           | Render blockie identicons for wallet addresses                               |
| `crypto_custom_symbol`         | string                           | No        | derived from network              | Overrides default token symbol (e.g. `USDC` on Ethereum)                     |
| `labels`                       | object                           | No        | English defaults                  | Overrides the fixed drawn strings (column headers, `Bill To:`, `Subtotal:`, footer lines) for non-English documents. Supply any subset — see **`labels`** below for every field |
| `crypto_payment`               | `{network,to_address,from_address,amount,currency}` | No | none          | Nested form of the `crypto_*` fields; `amount` accepts a string or a number |
| `password`                     | string                           | No        | `""`                              | When set, produces an AES-256 (`/V5 /R6`) password-encrypted PDF. Native: seed from OS CSPRNG. WASI WASM (`zig build wasm`): use the host-seeded `zigpdf_generate_invoice_encrypted` export. **Not available in the browser build** (`zig build wasm-web`), which has no entropy source and fails with `InsecureSeed` — see **Build surface** below |
| `owner_password`               | string                           | No        | = `password`                      | Permissions (owner) password; falls back to `password` when blank            |

### `preset` — one-word shorthand for a house look

`preset` is read **before every other field** and expands to the defaults
below. Everything it sets is only a *default*: an explicit key of the same
name in the payload still wins, and that holds per field — overriding
`document_type` on the `receipt` preset does not bring the tax rows back,
because the preset set `show_tax` as its own default.

| `preset` | Expands to |
|---|---|
| `"quote"`      | `document_type:"quote"`, `show_bank_details:false` |
| `"invoice"`    | `document_type:"invoice"`, `show_bank_details:true` |
| `"receipt"`    | `document_type:"receipt"`, `show_tax:false`, `show_branding:false`, `show_bank_details:false` (theme untouched — any `style` applies) |
| `"custom"`     | `document_type:"custom"` |
| `"classic"`    | `theme:"classic"` |
| `"squircle"`   | `theme:"squircle"`, `table_style:"bands"` |
| `"glass"`      | `theme:"glass"` |
| `"letterhead"` | `theme:"letterhead"` |
| `"minimal"`    | `table_style:"minimal"`, `show_branding:false` (the classic layout with a rule-only table — the Minimal **style** is `style:"minimal"`) |

`preset` names the document (quote/invoice/receipt/custom) *or* a look; to
choose both, pair a document preset with `style`:
`{"preset":"receipt","style":"glass"}`.

An unrecognised value is **refused**, not ignored: the parser returns
`UnknownPreset` and the diagnostic names the valid set
(`zigpdf_get_error()` → `JSON parse error: unknown "preset" (valid: quote,
invoice, receipt, custom, classic, squircle, glass, minimal, letterhead)`; the CLI prints the same on stderr and exits 1).

Omitting `preset` renders byte-identically to a build without the key.

### Rendering notes (all styles)

- Notes and payment terms honour `\n` line breaks; blank lines are kept.
- Long item lists paginate with the table header redrawn on each page; the
  totals block is kept together. Link annotations (pay buttons, branding) land
  on the page they are drawn on.
- Proof renders of every style × preset: `output/document-system/`
  (regenerate with `python3 output/document-system/build_matrix.py`).

### `labels` — the fixed drawn strings

Every string the template draws itself (as opposed to echoing from the
payload) is overridable through the optional `labels` object, for
non-English documents. Supply any subset; each field falls back to its
English default. The big title and the number label are **not** here — they
are the top-level `title` and `number_label`.

```json
{ "labels": { "bill_to": "Facturar a", "tax_prefix": "IVA", "total": "TOTAL:" } }
```

| `labels.` field | Default | Notes |
|---|---|---|
| **Meta rows (right column)** | | |
| `date` | `"Date:"` |  |
| `due_date` | `"Due Date:"` |  |
| **Party blocks** | | |
| `bill_to` | `"Bill To:"` | Classic layout heading |
| `from_card` | `"FROM"` | Rounded-card layouts (`theme` squircle/glass) only |
| `bill_to_card` | `"BILL TO"` | Rounded-card layouts only |
| `vat_prefix` | `"VAT"` | Rendered as `"VAT: <number>"` for both company and client |
| **Items-table column headers** | | |
| `description` | `"Description"` |  |
| `quantity` | `"Qty"` |  |
| `unit_price` | `"Unit Price"` |  |
| `line_total` | `"Total"` |  |
| **Totals block** | | |
| `subtotal` | `"Subtotal:"` |  |
| `tax_prefix` | `"Tax"` | Rendered as `"Tax (21%):"` — the percentage is appended. Also prefixes each per-rate row (`"VAT 20%"`) |
| `vat_column` | `"VAT"` | Rate-column header, mixed-rate documents only |
| `tax_on` | `"on"` | Word before each rate's net amount (`VAT 20% on £1,000.00`) |
| `tax_total` | `""` | Row under the per-rate rows; empty draws `"Total <tax_prefix>:"` |
| `total` | `"TOTAL:"` |  |
| **Footer sections** | | |
| `notes` | `"Notes:"` |  |
| `payment_terms` | `"Payment Terms:"` |  |
| `click_to_pay` | `"Click to Pay Online"` |  |
| **QR captions (overridden by `qr_label`)** | | |
| `scan_to_pay` | `"Scan to Pay"` |  |
| `bank_details` | `"Bank Details"` |  |
| `verify_invoice` | `"Verify Invoice"` |  |
| **Footer strap-lines by QR mode** | | |
| `footer_scan_to_pay` | `"Scan QR to Pay Online"` |  |
| `footer_bank_details` | `"Bank Transfer Details Above"` |  |
| `footer_verify` | `"Scan to Verify Invoice"` |  |
| `footer_verifactu` | `"VeriFactu Compliant Invoice"` |  |
| `thank_you` | `"Thank you for your business"` | Centred footer line, drawn for every QR mode |
| **Document system** | | |
| `valid_until` | `"Valid Until:"` | Quote due-date label (see `due_date_label`) |
| `amount` | `"Amount"` | Total-column header when `show_qty_columns:false` |
| `discount` | `"Disc."` | Discount-column header |
| `amount_paid` | `"Amount Paid:"` |  |
| `balance_due` | `"Balance Due:"` |  |
| `payment` | `"Payment"` | Minimal-style header column on a receipt without a buyer |
| `paid_in_full` | `"PAID IN FULL"` | The paid mark |
| `account_name` | `"Account name"` | Bank-details rows … |
| `bank_name` | `"Bank"` |  |
| `sort_code` | `"Sort code"` |  |
| `account_number` | `"Account no."` |  |
| `iban` | `"IBAN"` |  |
| `bic` | `"BIC / SWIFT"` |  |
| `payment_reference` | `"Reference"` | … (the block heading is `bank_details`) |
| `signature` | `"Authorised signature"` | Signature-block heading |
| `subject_prefix` | `"Re:"` | Letterhead subject line |
| `page`, `page_of` | `"Page"`, `"of"` | Minimal/letterhead page footer ("Page 2 of 3") |

### Build surface: what the browser WASM does *not* have

`zig build wasm-web` (`zig-out/lib/zigpdf_web.wasm`, the freestanding
browser build the Lutuno storefront loads) exports the plain generators
only. The `…_encrypted` exports —
`zigpdf_generate_invoice_encrypted` / `zigpdf_generate_letter_encrypted` —
exist **only** in the WASI build (`zig build wasm`) and the native FFI
library, because they need a host-supplied 32-byte CSPRNG seed.

Consequently a `password` / `owner_password` in the JSON has no effect in
the browser build: `zigpdf_generate_invoice` there has no entropy source, so
rather than emitting a weakly-keyed file it fails with
`PDF generation error: InsecureSeed`. Encrypt from the native library, the
WASI build, or the CLI.

#### `LineItem` (items[])

| Field         | Type   | Required? | Fallback | Notes                                           |
|---------------|--------|-----------|----------|-------------------------------------------------|
| `description` | string | No        | `""`     | Item name/description                           |
| `quantity`    | number | No        | `0`      | Printed with up to 2 decimals, trailing zeros trimmed (`2.5`, `3`) |
| `unit_price`  | number | No        | `0`      |                                                 |
| `total`       | number | No        | derived  | `quantity * unit_price * (1 - discount/100)`, rounded to cents, if omitted |
| `unit`        | string | No        | `""`     | Unit after the quantity in the Qty column (`"hrs"`, `"m²"`) |
| `discount`    | number | No        | `0`      | Percent off the line. Any non-zero discount adds a `Disc.` column (`10%`) |
| `tax_rate`    | number or `null` | No | document `tax_rate` | The line's own tax rate, a fraction `0`–`1` (`0.2` = 20%). Omitted/`null` → the document rate; anything else is refused (`InvalidItemTaxRate`, before anything is allocated). Lines resolving to more than one rate make a **mixed-rate document** (see **Per-line tax rates**) |

#### Per-line tax rates

Effective rate = the item's `tax_rate`, else the document `tax_rate`; the
adjustments are taxed at the document `tax_rate`. Rates are grouped by basis
points, `bp = round(rate × 10000)` (`invoice.taxBreakdown`). When the lines and
adjustments resolve to more than one rate the totals are integer pence
(`invoice.computeTotalsByRate`):

- line net pence = `round_half_away(total × 100)`, each adjustment likewise;
  a rate's net = the integer sum of its lines' pence, plus the adjustments'
  for the document rate;
- a rate's tax pence = `(net × bp + sign(net × bp) × 5000) / 10000`,
  truncating division (`123.50` at 5% → 618p; `20.70` at 5% → 104p);
- `tax_amount` = Σ per-rate tax pence; `subtotal` = Σ line pence; `total` =
  subtotal + Σadjustments + `tax_amount` − |`irpf_amount`|, in pence,
  converted to currency units only to print.

When everything resolves to one rate the document is totalled exactly as one
with that `tax_rate` and no line rates (`invoice.computeTotals`), and renders
byte-identically to it. Absent figures are derived and a supplied figure is
kept, except on a **mixed-rate document** — tax shown and more than one rate
in play — where
`tax_amount`, `subtotal` and `total` must each reconcile with the breakdown to
within half a cent or the parse (and the renderer) refuses it:
`TaxAmountMismatch`, `SubtotalMismatch`, `TotalMismatch`. At most 8 distinct
rates (`TooManyTaxRates`); a document `tax_rate` outside `0`–`1` that a line or
adjustment uses is `InvalidTaxRate`; a line total or adjustment that is not a
finite amount below 1e13 is `AmountOutOfRange`.

A mixed-rate document draws a rate column left of the line total in every
theme (header `labels.vat_column`; the other columns narrow to make room) and,
in place of the single `Tax (x%)` row, one row per rate in ascending order —
`<tax_prefix> 20%  on £1,000.00 … £200.00` — then `labels.tax_total`
(`Total <tax_prefix>:`). Classic, squircle and glass widen the totals block by
50pt to fit the rows. With one rate the single tax row names that rate.
`show_tax: false` suppresses the rows and the column; `blackbox` draws the
rows without the column.

### UI gap (invoice)

Fields accepted by the engine that the Svelte builder does not currently author:

- Invoices now **paginate** automatically (long item lists flow across pages with the table header redrawn per page; totals kept together on the last page) — no field to set
- `display_mode: "blackbox"` — engine supports single-line summary but the builder always sends `itemized`
- `table_style` (`bands`/`boxes`/`minimal`) — engine renders all three; the Quantify builder needs a toggle to author it
- `irpf_rate`/`irpf_amount` — engine renders the IRPF row; no Svelte UI yet (Spanish freelancer invoices)
- `payment_buttons[]` — engine renders multiple clickable pay buttons; builder needs UI to add Stripe/PayPal/etc rows
- `template_style` — no UI switcher; cosmetic-only today
- `logo_x`/`logo_y`/`logo_width`/`logo_height` — positioning is hard-coded in the builder
- `payment_button_url` / `payment_button_label` / `payment_button_color` / `payment_button_text_color` — no UI for clickable PDF buttons
- `verifactu_*` — Rust `generate_quote_pdf_zig` sets these when a quote has VeriFactu data; no Svelte UI
- `crypto_*` — invoiceData has the fields but the builder doesn't surface them; reached only via direct JSON edit
- `show_branding` / `branding_url` — always defaulted

---

## Template: `clean_quote`

Minimalist consultant-style layout with a single accent colour. Document
type is **derived from the `reference` prefix**:

| Prefix | Rendered word |
|--------|---------------|
| `QTE`  | `QUOTE`       |
| `INV`  | `INVOICE`     |
| `HND`  | `HANDOVER`    |
| `INS`  | `INSPECTION`  |

Any other prefix (or no prefix) defaults to `QUOTE`.

Shares the `ProposalData` schema with `proposal_legacy` — the JSON is
identical; the Zig renderer differs.

**Entry point**: `zigpdf_generate_clean_quote(json, out_len)`.

### Top-level fields

| Field                     | Type                   | Required? | Fallback                      | Notes                                                                 |
|---------------------------|------------------------|-----------|-------------------------------|-----------------------------------------------------------------------|
| `company_name`            | string                 | No        | `""`                          | Bold 18pt, left-aligned header                                        |
| `company_address`         | string                 | No        | `""`                          | Grey 9.5pt, below name                                                |
| `company_logo_base64`     | data_url               | No        | none                          | Accepted but not rendered in this template                            |
| `property_image_base64`   | data_url               | No        | none                          | Accepted but not rendered in this template                            |
| `client_name`             | string                 | No        | `""`                          | "PREPARED FOR" block, bold 13pt                                       |
| `client_address`          | string                 | No        | `""`                          | Grey 10.5pt; **truncated at first `\n`** (quirk — use first line only)|
| `reference`               | string                 | No        | `""`                          | Drives doc-type word — see prefix table above                         |
| `date`                    | string                 | No        | `""`                          | DATE label + value                                                    |
| `valid_until`             | string                 | No        | `""`                          | VALID UNTIL label + value                                             |
| `primary_color`           | hex_color              | No        | `#16a34a`                     | Hairlines, bullet dots, section labels                                |
| `secondary_color`         | hex_color              | No        | `#1e3a2f`                     | Accepted but not used in this template                                |
| `title_color`             | hex_color              | No        | `primary_color`               | Doc-type word (QUOTE/INVOICE/…)                                       |
| `sections`                | array<Section>         | No        | `[]`                          | See **Section** below                                                 |
| `footer`                  | object                 | No        | `{}`                          | See **Footer** below                                                  |

#### `Footer` (footer)

| Field            | Type   | Required? | Fallback            | Notes                                                                          |
|------------------|--------|-----------|---------------------|--------------------------------------------------------------------------------|
| `phone`          | string | No        | `""`                | Contact line in header                                                         |
| `email`          | string | No        | `""`                | Contact line in header                                                         |
| `website`        | string | No        | `""`                | Header + footer                                                                |
| `dashboard_text` | string | No        | derived from ref    | QR caption (grey 8pt); if empty, derived from `reference` prefix               |
| `dashboard_url`  | string | No        | `""`                | When non-empty, a QR is generated and rendered bottom-right on the final page  |

#### `Section` (sections[])

The `type` field is a discriminator; different types use different subsets of fields.

| Field           | Type                                             | Required? | Fallback | Notes                                                                                      |
|-----------------|--------------------------------------------------|-----------|----------|--------------------------------------------------------------------------------------------|
| `type`          | `enum("text"\|"metrics"\|"table"\|"chart")`      | No        | `"text"` | `chart` is **unsupported** in the clean_quote renderer — degrades to text                  |
| `heading`       | string                                           | No        | `""`     | Section title. Special triggers: containing "Included"/"Includes" → bulleted list rendering; "Next Steps"/"Notes"/"Terms" → smaller-body rendering |
| `content`       | string                                           | No        | `""`     | Prose. `- ` or `* ` prefix at line start renders as a bullet with the accent colour        |
| `metric_items`  | array<MetricItem>                                | No        | `[]`     | For `type="metrics"`                                                                       |
| `table_items`   | array<TableItem>                                 | No        | `[]`     | For `type="table"`                                                                         |
| `subtotal`      | number                                           | No        | `0`      | Rendered under the table; hidden when `0` and no tax                                        |
| `tax_rate`      | number                                           | No        | `0`      | Fraction; when `> 0`, a VAT line is rendered above Total                                    |
| `total`         | number                                           | No        | `0`      | Bold total row; hidden when `0`                                                            |
| `notes`         | string (nullable)                                | No        | `null`   | Prose block below the table (table sections only)                                          |
| `chart_spec`    | object                                           | No        | `null`   | Parsed but **unsupported** — degrades to a text section                                    |

#### `MetricItem` (sections[].metric_items[])

| Field   | Type   | Required? | Fallback | Notes                                             |
|---------|--------|-----------|----------|---------------------------------------------------|
| `label` | string | No        | `""`     | Small bold 9pt label (grey)                       |
| `value` | string | No        | `""`     | Large bold value; auto-scales 12–20pt to fit      |

#### `TableItem` (sections[].table_items[])

| Field         | Type   | Required? | Fallback | Notes                 |
|---------------|--------|-----------|----------|-----------------------|
| `description` | string | No        | `""`     |                       |
| `quantity`    | number | No        | `0`      |                       |
| `unit_price`  | number | No        | `0`      |                       |
| `total`       | number | No        | derived  |                       |

### UI gap (clean_quote)

- `secondary_color` — accepted; never exposed in the builder
- `company_logo_base64` / `property_image_base64` — accepted but the renderer doesn't place them
- `footer.dashboard_url` — generates a QR on the last page; **no Svelte UI** to set it
- Bullet content inside text sections (`- item` prefix) — no UI primitive; reached only via raw content prose or direct JSON edit
- `chart_spec` — accepted but degrades to text; don't bother surfacing until Zig supports it

---

## Template: `letter_quote`

Premium letter-format quote (Montserrat embedded TrueType, gold hairline
separators, optional watermark, two-page description + itemised estimate
flow). See `templates/LETTER_QUOTE_GUIDE.md` for the authoring guide and
`templates/reformas_sample.json` for the canonical example.

**Entry point**: `zigpdf_generate_letter_quote(json, out_len)`.

### Top-level fields

| Field       | Type                       | Required? | Fallback | Notes                                                                |
|-------------|----------------------------|-----------|----------|----------------------------------------------------------------------|
| `company`   | object                     | No        | `{}`     | See **Company** below                                                |
| `client`    | string                     | No        | `""`     | Displayed after the `CLIENTE:` label (letter-spaced, bold)           |
| `date`      | string                     | No        | `""`     | Displayed after the `FECHA:` label (free-form; not parsed)           |
| `style`     | object                     | No        | `{}`     | See **Style** below                                                  |
| `pages`     | array<Page>                | No        | `[]`     | Each page is either `description` or `itemized` — see below          |

#### `Company` (company)

| Field   | Type   | Required? | Fallback | Notes                                                                 |
|---------|--------|-----------|----------|-----------------------------------------------------------------------|
| `name`  | string | No        | `""`     | Hero title — centred, bold, letter-spaced, 28pt                       |
| `phone` | string | No        | `""`     | Subtitle line (phone · email), letter-spaced                           |
| `email` | string | No        | `""`     | Subtitle line                                                          |

#### `Style` (style)

| Field                | Type                    | Required? | Fallback      | Notes                                                                                     |
|----------------------|-------------------------|-----------|---------------|-------------------------------------------------------------------------------------------|
| `primary_color`      | hex_color               | No        | `#1a2a5e`     | Title, labels, section headings (navy default)                                            |
| `accent_color`       | hex_color               | No        | `#e8a83d`     | Hairline separators + TOTAL row colour (gold default)                                     |
| `font_family`        | `enum("montserrat"\|"helvetica")` | No | `"helvetica"` | Only `"montserrat"` triggers the embedded TTF; anything else falls back to Helvetica       |
| `watermark_image`    | string (path or data_url)| No       | none          | Filesystem path OR `data:image/…;base64,…` URL; auto-wrapped to PNG data URL if raw base64 |
| `watermark_opacity`  | number                  | No        | `0.08`        | 0.0–1.0; only emitted when a watermark is present                                          |
| `watermark_scale`    | number                  | No        | `0.60`        | Fraction of page width; only emitted when a watermark is present                          |

#### `Page` (pages[]) — discriminator `type`

Two variants. `type="description"` for the prose letter page; `type="itemized"` for the estimate page.

##### Page type: `description`

| Field     | Type                    | Required? | Fallback | Notes                                                                      |
|-----------|-------------------------|-----------|----------|----------------------------------------------------------------------------|
| `type`    | `"description"`         | Yes       | —        | Discriminator                                                              |
| `blocks`  | array<DescriptionBlock> | No        | `[]`     | Ordered content blocks; rendered sequentially with vertical spacing        |

###### `DescriptionBlock` — discriminator `type`

| Field   | Type                                              | Required?              | Fallback       | Notes                                                         |
|---------|---------------------------------------------------|------------------------|----------------|---------------------------------------------------------------|
| `type`  | `enum("heading"\|"paragraph"\|"bullets")`         | Yes                    | —              | Determines rendering                                          |
| `text`  | string                                            | for heading, paragraph | `""`           | Inline `**bold**` markers honoured (wrap-safe)                |
| `items` | array<string>                                     | for bullets            | `[]`           | Bullet items; inline `**bold**` honoured                      |

##### Page type: `itemized`

| Field                | Type                      | Required? | Fallback         | Notes                                                                            |
|----------------------|---------------------------|-----------|------------------|----------------------------------------------------------------------------------|
| `type`               | `"itemized"`              | Yes       | —                | Discriminator                                                                    |
| `subtitle`           | string                    | No        | `""`             | Centred banner (e.g. `PRESUPUESTO ESTIMADO`); rendered in accent colour          |
| `project_label`      | string                    | No        | `""`             | Left half of project row (e.g. `PROJECT`, `DESCRIPCIÓN DE PROYECTO`)             |
| `project_description`| string                    | No        | `""`             | Right half (bold, letter-spaced)                                                 |
| `sections`           | array<ItemizedSection>    | No        | `[]`             | Section groupings of line items                                                  |
| `currency`           | string                    | No        | `""`             | Symbol (`€`, `£`, `$`, `¥`) for formatted totals                                 |
| `subtotal`           | number                    | No        | `0`              | Numeric subtotal                                                                 |
| `tax_rate`           | number                    | No        | `0`              | Fraction (e.g. `0.21` for 21%)                                                   |
| `total`              | number                    | No        | `0`              | Numeric total                                                                    |
| `subtotal_text`      | string                    | No        | derived          | Pre-formatted string (e.g. `€20.310`); preferred for locale-aware formatting     |
| `tax_text`           | string                    | No        | derived          | Pre-formatted tax amount                                                         |
| `total_text`         | string                    | No        | derived          | Pre-formatted total                                                              |

###### `ItemizedSection` (sections[])

| Field     | Type           | Required? | Fallback | Notes                                                                      |
|-----------|----------------|-----------|----------|----------------------------------------------------------------------------|
| `heading` | string         | No        | `""`     | Section heading (upper-case convention, rendered bold in primary colour)   |
| `items`   | array<string>  | No        | `[]`     | Line items; inline `**bold**` honoured (inclusion tags, etc.)              |

### UI gap (letter_quote)

- **`pages[]` as a structured author surface** — the Svelte builder currently auto-derives description page blocks from `notes` (split on `\n\n`) and `payment_terms` (heuristically bulleted). There is no UI for: direct heading blocks, explicit paragraph boundaries, per-item inline `**bold**` markers, per-section item grouping on the itemised page
- **`subtitle` override** — auto-chosen as `INVOICE` / `ESTIMATE` from `invoiceData.document_type`; no UI for `PRESUPUESTO ESTIMADO` / custom subtitles
- **`project_label` / `project_description` override** — currently sourced from `invoiceData.blackbox_description`; no explicit separation
- **Multi-section grouping on the itemised page** — builder always produces one default section; no UI to split line items into categories (`CUARTO DE BAÑO` vs `COCINA`)
- **Watermark** — already surfaced via ZigPdfSettings (global), but no per-quote override
- **`subtotal_text` / `tax_text` / `total_text` formatted strings** — serializer generates these; builder uses naive `formatCurrencyLetterQuote` (EUR-only heuristic)

---

## Template: `letter`

Flowing-prose **letter** with a Markdown body, a letterhead + signature, and an
optional full-page background image. Unlike `letter_quote` (fixed one-page-per-
block), the body is laid out by the Markdown engine, so it **flows across pages**
(headings, paragraphs, lists, blockquotes, code, and tables all supported) and
the background image repeats on every page behind the text. On multi-page
letters, page 1 carries the full letterhead/recipient block; continuation pages
get a compact running header (company name + "Re: subject" + rule), and every
page gets a footer (company name + `N / M`).

C export `zigpdf_generate_letter` / `zigpdf_generate_letter_to_file` (native
static/shared, iOS, Android); WASM export `zigpdf_generate_letter` (both
`wasm` and `wasm-web`); CLI `pdf-gen --letter-md in.json out.pdf`; lib
`generateLetterFromJson` / `generateLetter(LetterInput)`. Source: rendered by
`markdown.zig` (`letter.zig` is the JSON shim).

| Field | Type | Req | Default | Notes |
|---|---|---|---|---|
| `body_markdown` | string (Markdown) | Yes | `""` | The letter body. Tables (`\| … \|`), headings, lists, bold/italic render; `[text](url)` links render as **clickable** annotations on whatever page they land. Struck-through, highlighted and coloured text and CriticMarkup redlines render anywhere inline, table cells included (see *Marking text* in `JSON_GUIDE.md`). Flows across pages |
| `background_image` | string | No | `""` | Full-page background. File path, `data:` URL, or raw base64. Drawn behind every page |
| `background_opacity` | number | No | `1.0` | `<1` paints it faint (watermark-like, e.g. `0.10`) |
| `background_fit` | `enum("cover"\|"contain"\|"stretch")` | No | `"cover"` | `cover` fills + crops; `contain` letterboxes; `stretch` distorts to page |
| `company_name` | string | No | `""` | Letterhead title (accent colour, bold) |
| `company_address` | string | No | `""` | Newline- or `\|`-separated lines under the title |
| `sender_contact` | string | No | `""` | One contact line (email · phone) |
| `date` | string | No | `""` | Letter date |
| `reference` | string | No | `""` | Rendered as `Ref: <reference>` |
| `recipient_name` | string | No | `""` | Bold recipient line |
| `recipient_address` | string | No | `""` | Newline- or `\|`-separated recipient lines |
| `subject` | string | No | `""` | Rendered as `Re: <subject>` (bold) |
| `closing` | string | No | `""` | e.g. `"Yours sincerely,"` |
| `signature_name` | string | No | `""` | Bold name under signature space |
| `signature_title` | string | No | `""` | Grey title under the name |
| `images` | array | No | `[]` | `[{"name", "data"}]`: PNG/JPEG (base64 or `data:` URL) shown by `![alt](name)` in the body, on a line of its own or inside text, a list item or a table cell; matched by whole reference or file name; never read from disk. At most 1,024 images and 100 million decoded pixels |
| `signature_image` | string | No | `""` | Drawn/scanned signature (path, `data:` URL or raw base64; PNG with transparency recommended), 40pt tall, in place of the blank signature gap |
| `accent_hex` | hex_color | No | `#1a1a1a` | Letterhead title + accents |
| `margin` | number | No | `64` | Uniform page margin (points) |
| `justify` | bool | No | `false` | Justify body paragraphs to both margins (last line stays ragged). For plain markdown, set `justify: true` in YAML frontmatter instead |
| `password` | string | No | `""` | When set, the PDF is **AES-256 encrypted** (ISO 32000-2 /V5 /R6) — the open password. Validated by qpdf/pikepdf/Acrobat. Native targets only (WASM has no CSPRNG seed) |
| `owner_password` | string | No | `password` | Permissions password (full access); defaults to `password` when blank |

Caveats: PNG transparency is embedded as a soft mask, so a transparent image
composites over coloured regions. No Svelte UI yet — author via JSON / CLI / WASM.

**Markdown the body understands** (also `zigpdf_generate_markdown`; the header of
`src/markdown.zig` is the full list):

- Lists nest by indentation: two spaces or more, or a tab, up to 6 deep. An
  indented line under an item continues it. An item prints the number typed on
  it, except that a repeated number counts on: `1. 1. 1.` prints 1, 2, 3;
  `4. 5. 7.` prints 4, 5, 7.
- An image inside text stands on the baseline at its natural size (96 dpi), no
  wider than the line or cell. One that is missing or unreadable prints its alt
  text; an image on a line of its own that is missing is left out.
- `\|` is a pipe inside a table cell. A row with more cells than the header
  widens the table.
- Every link is clickable, up to 20,000 a document (`TooManyAnnotations` past
  that). `javascript:`, `vbscript:`, `data:` and `file:` targets stay plain text.
- A word wider than its line, a table row or code block taller than a page:
  all wrap or continue on the next page.

**Amounts**, in every template that prints one (prices, quantities, totals, tax
rates, chart values): a finite number up to 10^13, or text holding one plain
number (`"12.50"`, `" -3 "`, `"1e3"`). Absent, `null` and `""` mean the amount is
not given, and take the field's fallback. Anything else is refused with
`UnreadableAmount` and a message naming the field, such as `items[1].unit_price
is "£12"`: currency and percent signs, words, a `{{placeholder}}` left in, and
any comma, because `"1,234"` is a thousand in one country and a fraction in
another. A letter quote's `subtotal` or `total` may be anything when its `*_text`
replaces it. `crypto_payment.amount` is digits with at most one point.

**Local files.** Image fields that take a file path read any regular file the
process can. That is for an app rendering its own data. A server rendering JSON
it was sent calls `zigpdf_refuse_local_files()` once at start (Zig:
`local_files.refuse()`, CLI: `--no-local-files`): then no field reads a file or
shows whether one exists, a document naming one fails with an error, and base64
and `data:` URLs still work. It holds for the whole process and cannot be undone.
`zigpdf_web.wasm` has no filesystem, so it has no such call; `zigpdf.wasm` only
reaches files its host opens to it.

**Characters outside WinAnsi**, in every template: the fonts cannot draw them,
so the nearest character stands in (`−` as `-`, narrow spaces as spaces, `Ł` as
`L`), a decomposed accent is recombined, zero-width characters are skipped, and
anything else prints `?`.

---

## Template: `solar_letter`

A **one-page A4 personalised solar letter** from an installer to a householder:
a gradient bar, logo and contact line, the address block, a headline with one
phrase highlighted, the intro, the roof picture full width, up to three figure
cards, the package as ticked columns, an offer block with a QR code, a phone
strip, accreditation marks and small print. Colours come from a six-colour
theme in the payload. Everything about the
installer (name, logo, colours, marks) arrives in the payload; the template
holds layout and the wording the law requires. Figures are display strings
formatted by the caller. Samples: `templates/solar-letter/{price,finance,grant}.json`.

C exports (native, iOS, Android): `zigpdf_generate_solar_letter`,
`zigpdf_generate_solar_letter_to_file`. WASM (`wasm` and `wasm-web`):
`zigpdf_generate_solar_letter` with the `(ptr, len, out_len)` ABI. CLI:
`pdf-gen --solar-letter in.json out.pdf`. Lib: `solar_letter.generate`.
Source: `src/solar_letter.zig`.

| Field | Type | Req | Notes |
|---|---|---|---|
| `installer.name` / `phone` / `website` | string | ✓ | Website is linked; phone is a `tel:` link in the strip |
| `installer.logo` | image | ✓ | PNG/JPEG as base64, `data:` URL or (CLI) path; fitted to 150×44 pt |
| `installer.theme.ink_hex` | `#RRGGBB` | ✓ | Headline text, darkest figure card, phone strip |
| `installer.theme.dark_hex` | `#RRGGBB` | ✓ | Middle figure card, offer gradient start, header phone, top bar start |
| `installer.theme.primary_hex` | `#RRGGBB` | ✓ | First figure card, offer gradient end, tick circles |
| `installer.theme.accent_hex` | `#RRGGBB` | ✓ | Headline highlighter, price and figures, phone number on dark |
| `installer.theme.label_hex` | `#RRGGBB` | ✓ | Small capitals on dark (card and offer labels) |
| `installer.theme.link_hex` | `#RRGGBB` | ✓ | Website and date line, top bar end |
| `installer.accreditations` | image[] | | Up to 10 marks, scaled to one row |
| `installer.legal_line` | string | | Appended to the small print |
| `letter.reference` / `date` | string | ✓ | Header, right |
| `letter.recipient` | string[] | ✓ | 2 to 7 address lines |
| `letter.headline` | string | ✓ | Up to 2 lines at 25.5 pt |
| `letter.headline_highlight` | string | | A phrase of the headline drawn over a highlighter band (refused if not in the headline) |
| `letter.intro` | string | ✓ | Up to 4 lines |
| `letter.qr_url` | string | ✓ | Must be `https://`; drawn as a vector QR code and linked |
| `letter.qr_caption` | string | ✓ | Up to 2 lines under the QR code |
| `letter.small_print` | string | ✓ | Fills the space left at the foot of the page |
| `package[]` | `{label, value}` | ✓ | 1 to 4 ticked columns under the figure cards |
| `stats[]` | `{label, value, note?}` | ✓ | 1 to 3 figure cards in a row under the picture |
| `image.src` | image | ✓ | Roof picture, full width, cropped to fill its box |
| `image.caption` | string | | One line over the foot of the picture |
| `offer.kind` | `price` \| `finance` \| `grant` | ✓ | Selects the fields below |

Offers (unknown fields are refused, so a grant letter can't carry a price):
- **price**: `headline`, `price`, `price_note?`, `includes[]?` (up to 3).
- **finance**: `headline`, `monthly`, `apr`, `term_months`, `interest_rate`,
  `credit`, `deposit`, `cash_price`, `total_payable`, `lender`,
  `other_charges?`. These are the parts of a representative example
  (FCA CONC 3.5.5R); the template writes the example sentence and shows the
  representative APR at the same size as the monthly payment
  (CONC 3.5.7R(2)).
- **grant**: `scheme`, `headline`, `body`, `criteria[]` (1 to 4).

Refusals (an error naming the field, never a PDF): a missing, unknown or
empty field; a character outside the fonts' character set (WinAnsi); a colour
that isn't `#RRGGBB`; a non-https QR address; an image that isn't a PNG or
JPEG; a list outside its limits; text too long for its space on the page.

---

## Template: `legend_letter`

A `letter` whose **body is rendered from a [zig_legend](../zig_legend/README.md)
template** against a **typed legend**, for pre-constructed letters with
outcome branches (e.g. the debt-recovery pack in `templates/letters/`). The
template renders to Markdown, which is laid out exactly like `letter`.

C exports (native, iOS, Android): `zigpdf_generate_legend_letter`,
`zigpdf_generate_legend_letter_to_file`, `zigpdf_legend_render_text`,
`zigpdf_legend_describe`. WASM (`wasm` and `wasm-web`): the same names minus
`_to_file`, with the `(ptr, len, out_len)` ABI. CLI: `pdf-gen --legend-letter
in.json out.pdf`, `pdf-gen --legend-describe in.json [out.json]`. Lib:
`legend_letter.generate` / `renderText` / `describe`. Source:
`src/legend_letter.zig`.

| Field | Type | Req | Default | Notes |
|---|---|---|---|---|
| `legend_toml` | string (TOML) | Yes | — | The legend: `[[var]]` declarations (`name`, `type` = `string`\|`enum`\|`int`\|`money`\|`date`\|`bool`\|`list`, `values`, `value` default, `required`, `currency`, `decimals`, `min`/`max`, `by` + `[var.map]`, `sep`/`join`) and `[[scenario]]` binding sets. See the zig_legend README |
| `template` | string | Yes | — | zig_legend template producing the Markdown body: `{NAME}`, filters (`{DATE\|long}`, `{AMOUNT\|plain}`, `{LIST\|bullets}` …), `{?VAR=value}…{:}…{/}` blocks, `{! comments }` (one line each) |
| `scenario` | string | No | none | Name of a `[[scenario]]` in the legend |
| `bindings` | object | No | `{}` | `{"VAR": value}`; strings bind as-is, numbers and booleans as text, arrays bind `list` variables (joined by the variable's `sep`), `null` is skipped. Highest precedence: bindings > scenario > legend default; `by` variables then follow their map |
| `letter` | object | No | `{}` | Any `letter` field (table above) except `body_markdown`. The text fields `company_name`, `company_address`, `sender_contact`, `date`, `reference`, `recipient_name`, `recipient_address`, `subject`, `closing`, `signature_name`, `signature_title` are rendered as templates with the same bindings; others (images, colour, margin, password) pass through |

**Refusals.** The call returns NULL (WASM: 0; CLI: exit 1) with the reason in
`zigpdf_get_error()` as `Legend letter: <where>: <what>`, and no PDF is made,
when:

| Case | Example message |
|---|---|
| input is not a JSON object / a field has the wrong type | `Legend letter: 'legend_toml' is required` |
| legend does not load | `Legend letter: legend: enum variable 'DEBTOR_TYPE' has no values` |
| template does not parse | `Legend letter: template line 3: tag spans a line break` |
| template or letter field uses an undeclared name (in any branch) | `Legend letter: template uses 'GHOST', which the legend does not declare` |
| unknown scenario | `Legend letter: bindings: unknown scenario 'nope'` |
| binding of an undeclared variable | `Legend letter: bindings: 'AMOUNT_OUTSTANDNG' is not in the legend` |
| value fails its type | `Legend letter: bindings: 'partnership' is not a value of enum 'DEBTOR_TYPE'` (also dates, money decimals, int bounds, booleans) |
| binding a dependent (`by`) variable | `Legend letter: bindings: 'COMPENSATION' follows 'DEBT_BAND'; bind 'DEBT_BAND' instead` |
| required variable unbound or blank | `Legend letter: bindings: required variable 'SALUTATION' is not bound` / `… is blank` |
| a taken branch uses an unbound variable | `Legend letter: template line 18: 'PAY_BY' is not bound` |
| the body renders empty | `Legend letter: template rendered an empty body` |

**`zigpdf_legend_render_text`** takes the same input and returns JSON
`{"body_markdown": "...", "letter": {<the rendered text fields>}}`, for a
preview or an email body.

**`zigpdf_legend_describe`** takes `{"legend_toml": "...", "template": "..."?}`
and returns JSON for building a form:

```json
{"name": "Statutory late-payment interest claim (England and Wales)",
 "variables": [
   {"name": "DEBTOR_TYPE", "type": "enum", "required": true, "description": "…",
    "default": null, "values": ["company", "sole_trader"], "used_by_template": true},
   {"name": "PRINCIPAL", "type": "money", "required": true, "description": "…",
    "default": null, "values": [], "currency": "GBP", "decimals": 2, "used_by_template": true},
   {"name": "COMPENSATION", "type": "money", "required": false, "description": "…",
    "default": null, "values": [], "currency": "GBP", "decimals": 2,
    "by": "DEBT_BAND", "map": {"under_1000": "40", "1000_to_9999": "70", "10000_or_more": "100"},
    "used_by_template": true}],
 "scenarios": [{"name": "company-unpaid", "set": {"DEBTOR_TYPE": "company", "…": "…"}}],
 "template": {"variables": ["SALUTATION", "INVOICE_NUMBER", "…"], "undeclared": []}}
```

`int` variables add `min`/`max`, `list` variables add `sep`. `used_by_template`
and `template` appear only when a template is passed.

### Vendoring: sibling directories

The engine imports zig_legend, zig_toml and zig_docx as **relative-path
modules** (`build.zig`: `../zig_legend/src/lib.zig`, `../zig_toml/src/lib.zig`,
`../zig_docx/src/docx.zig`), like the seal's `../zig-quantum-encryption`. An
app that vendors `programs/zig_pdf_generator` as a source copy must copy these
beside it, keeping the layout:

| Directory | Files that must be present |
|---|---|
| `zig_legend/src/` | `lib.zig`, `diag.zig`, `template.zig`, `legend.zig`, `render.zig`, `plan.zig`, `golden_test.zig` |
| `zig_toml/src/` | `lib.zig`, `toml.zig` |
| `zig_docx/src/` | `docx.zig`, `ffi.zig`, `xml.zig`, `zip.zig`, `zip_writer.zig`, `rels.zig`, `styles.zig`, `mdx.zig`, `md_parser.zig`, `docx_writer.zig`, `xlsx.zig`, `fra.zig`, and `pdf.zig`, `claude_code.zig`, `anthropic.zig`, `chunker.zig`, `tier1_anchors.zig` |
| `zig_docx/include/` | `zig_docx.h` (C declarations of the `zig_docx_*` functions libzigpdf exports) |
| `zig-quantum-encryption/src/` | `ml_dsa.zig` and the files it imports (already required for the seal) |

Zig loads every file named by an `@import`, even one whose declaration is
never used, so these must exist although none of their code is compiled into
the engine: zig_legend's `golden_test.zig` (imported
from a test block) and zig_docx's `pdf.zig` and `claude_code.zig` (which start
`pdftotext`/`mutool` and `claude` processes), `anthropic.zig`, `chunker.zig`
and `tier1_anchors.zig` (declared in `docx.zig`, referenced by nothing the
engine uses). None of their strings or symbols appear in any engine library.
Not needed: zig_legend's `main.zig`, zig_docx's `main.zig`, `wasm.zig` and
`testdata/`. This list was checked by building every target and the tests
from a copy holding only these files. Copying the three `src/` directories
whole is the simple rule.

zig_legend and zig_toml are pure Zig with no libc or OS calls. zig_docx uses
libc's allocator where libc is linked and otherwise WASM memory or pages, so
all three build for every engine target (native, iOS, Android,
`wasm32-wasi`, `wasm32-freestanding`).

---

## Word documents: zig_docx and the letter bridges

libzigpdf carries **zig_docx** (`programs/zig_docx`): every library the
engine builds (native static/shared, iOS, iOS simulator, Android, both WASM
modules) exports its C API unchanged —
`zig_docx_md_to_docx(_with_images)`, `zig_docx_to_markdown(_with_images)`,
`zig_docx_xlsx_to_csv`, `zig_docx_xlsx_sheet_names`, `zig_docx_info`,
`zig_docx_fra_from_json`, `zig_docx_alloc`, `zig_docx_free`,
`zig_docx_free_string`, `zig_docx_free_info`, `zig_docx_free_markdown_result`,
`zig_docx_version`. Their declarations are **`zig_docx.h`**
(`programs/zig_docx/include/`), not `zigpdf.h`: include both. Memory from a
`zig_docx_*` call is freed with the `zig_docx_free*` functions, never
`zigpdf_free`. zig_docx's PDF-to-text path (which runs `pdftotext`/`mutool`)
is not part of the engine on any target.

Three engine exports connect Word documents and letters. Errors return NULL
(WASM: 0) with `zigpdf_get_error()` = `DOCX: <reason>`, e.g.
`DOCX: input is not a DOCX file (no ZIP signature)`,
`DOCX: input has no word/document.xml, so it is not a Word document`,
`DOCX: the Word text is not a valid template: …`.

| Export (C) | WASM signature | Does |
|---|---|---|
| `uint8_t* zigpdf_docx_to_letter(const uint8_t* docx, size_t docx_len, const char* letter_json /* or NULL */, size_t* out_len)` | `(docx_ptr, docx_len, json_ptr /* or 0 */, json_len, out_len)` | The Word body laid out as a `letter` PDF. `letter_json` is the letter frame: every `letter` field except `body_markdown`. Word images are carried across |
| `uint8_t* zigpdf_docx_to_legend_template(const uint8_t* docx, size_t docx_len, size_t* out_len)` | `(docx_ptr, docx_len, out_len)` | A Word letter with `{PLACEHOLDERS}` as a zig_legend template; JSON below |
| `uint8_t* zigpdf_legend_letter_to_docx(const char* json, size_t* out_len)` | `(json_ptr, json_len, out_len)` | A legend letter (the `legend_letter` input) as an editable `.docx` |

CLI: `pdf-gen docx-letter in.docx [frame.json] [-o out.pdf]`,
`pdf-gen docx-template in.docx [-o out.json]`,
`pdf-gen --legend-letter-docx in.json out.docx`.

**What comes across from Word.** Headings (Title/Heading 1 → `#`, Heading 2 →
`##`, …), paragraphs, bold/italic, hyperlinks (http/https/mailto/relative
only), strike-through, bulleted and numbered list items with their nesting and
numbers (an item Word labels `(a)` or `2.1` is a paragraph starting with that
label; a numbered heading keeps its number), tables (first row as the header; a
merged cell's text stays in its first column and the others are empty; a table
inside a cell becomes that cell's text), line breaks (as new paragraphs) and
pictures (PNG or JPEG at natural size, capped to the text width and half a
page, each on its own line or in its table cell; PNG transparency is kept as a
PDF soft mask). Text boxes follow the paragraph they are anchored in; a
footnote or endnote prints `[1]` where it is referred to and its text at the
end. In a letter, characters Markdown would read as marks (`5*3*2`) print as
typed. Not carried: headers and footers, fonts, colours, underline, alignment,
page layout. Tracked deletions, the old place of moved text and field codes are
left out.

**`zigpdf_docx_to_legend_template` output**

```json
{"template": "# Account statement\n\nDear {CLIENT_NAME},\n\n…{?STATUS=\"paid\"}…{:}…{/}\n",
 "placeholders": ["CLIENT_NAME", "INVOICE_NO", "STATUS", "BALANCE", "PAY_BY"],
 "legend_toml": "# Drafted from the 5 placeholder(s) …\n[[var]]\nname = \"CLIENT_NAME\"\ntype = \"string\"\nrequired = true\n…",
 "images": [{"name": "1-image1.png", "data": "data:image/png;base64,…"}]}
```

- `placeholders`: every name the template reads, in first-use order.
- `legend_toml`: a legend declaring each one, typed from its use — compared in
  `{?X=value}` → enum of the values seen; `{?X}` → bool; `|long`/`|us`/`|uk`
  → date; `|plain` → money (GBP); `|bullets`/`|lines`/`|count` → list; else
  string; all `required`. Review it, widen enums to every outcome, add
  scenarios.
- `images`: pass them as `letter.images` when rendering; the template refers
  to them as `![Image N](N-name.png)`.

**Placeholders Word has mangled.** Word splits a paragraph's text into runs
wherever an edit, a spelling mark or a formatting change happened, so
`{CLIENT_NAME}` may arrive as `{CLI` + `ENT_NAME}`, half of it bold, with
proofing and bookmark elements between; autocorrect makes quotes curly. The
converter joins the runs, and inside each `{…}` on one line (at most 256
bytes) gives the whole tag the formatting of its opening brace, turns curly
quotes into straight ones and no-break spaces into spaces, drops zero-width
characters and soft hyphens, trims spaces just inside the braces, and accepts
full-width `｛｝`. `{{` stays a literal brace. Text outside tags is not
changed. If the result is not a valid template (an unclosed `{?…}` block, an
unknown filter), the call fails with the zig_legend parser's reason.

**`letter.images` and `letter.letterhead_image`.** The `letter` and
`legend_letter` inputs accept `"images": [{"name": "1-image1.png", "data":
"<base64 or data: URL>"}]` for `![alt](name)` lines in the body; an image is
matched by the whole reference or its file name and is only ever read from
this list, never the filesystem. `zigpdf_legend_letter_to_docx` also takes
`letter.letterhead_image` (PNG or JPEG, base64 or `data:` URL) as the Word
letterhead; without it the company name, address and contact are written as
text at the top.

---

## Template: `presentation`

Freeform canvas-style renderer. Used for multi-page pitch decks with
absolute-positioned elements. The Tauri app exposes this under the name
**"proposal"** — see the routing note at the top of this doc.

**Entry point**: `zigpdf_generate_presentation(json, out_len)` (no to-file
variant; the CLI uses `--presentation <in> <out>`).

### Top-level fields

| Field                 | Type            | Required? | Fallback                          | Notes                                   |
|-----------------------|-----------------|-----------|-----------------------------------|-----------------------------------------|
| `page_size`           | object          | No        | `{ width: 1920, height: 1080 }`   | Canvas dimensions of every page without its own |
| `pages`               | array<Page>     | Yes       | —                                 | Each page has a background + elements. Without one (and without `crypto_payment`) the call fails with `NoPages` |
| `default_font_size`   | number          | No        | `24`                              | Fallback for text elements without their own value |
| `default_text_color`  | hex_color       | No        | `#000000`                         | Fallback for text elements              |
| `default_background`  | hex_color       | No        | `#ffffff`                         | Fallback for pages without `background_color` |

#### `PageSize` (page_size)

| Field    | Type   | Required? | Fallback | Notes                    |
|----------|--------|-----------|----------|--------------------------|
| `width`  | number | No        | `1920`   | Points, up to 14,400     |
| `height` | number | No        | `1080`   | Points, up to 14,400     |

#### `Page` (pages[])

| Field              | Type              | Required? | Fallback | Notes                                        |
|--------------------|-------------------|-----------|----------|----------------------------------------------|
| `page_size`        | PageSize          | No        | the document's | This page's own size, so one document can mix portrait, landscape and other sizes. A side left out takes the document's. `y` is measured from this page's top |
| `background_color` | hex_color         | No        | white    | Inherits `default_background` when absent    |
| `elements`         | array<Element>    | No        | `[]`     | See **Element** variants below               |

#### `Element` (pages[].elements[]) — discriminator `type`

Seven element types. Coordinate system: top-left origin in points.

##### `type: "text"`

| Field         | Type                                | Required? | Fallback       | Notes                                                   |
|---------------|-------------------------------------|-----------|----------------|---------------------------------------------------------|
| `content`     | string                              | No        | `""`           | UTF-8 accepted; decoded to WinAnsi at render time       |
| `x`, `y`      | number                              | No        | `0`, `0`       |                                                         |
| `font_size`   | number                              | No        | `24`           |                                                         |
| `font_weight` | `enum("normal"\|"bold")`            | No        | `"normal"`     |                                                         |
| `font_style`  | `enum("normal"\|"italic")`          | No        | `"normal"`     |                                                         |
| `color`       | hex_color                           | No        | `#000000`      |                                                         |
| `align`       | `enum("left"\|"center"\|"right")`   | No        | `"left"`       |                                                         |
| `max_width`   | number                              | No        | none           | When set, enables word wrap                             |
| `line_height` | number                              | No        | `1.4`          | Multiplier of font_size                                 |

##### `type: "bullet_list"`

| Field          | Type            | Required? | Fallback    | Notes                                      |
|----------------|-----------------|-----------|-------------|--------------------------------------------|
| `items`        | array<string>   | No        | `[]`        | Bullet items                               |
| `x`, `y`       | number          | No        | `0`, `0`    |                                            |
| `font_size`    | number          | No        | `18`        |                                            |
| `color`        | hex_color       | No        | `#000000`   | Item text                                  |
| `bullet_color` | hex_color       | No        | `#2563eb`   | Bullet dot colour                          |
| `line_spacing` | number          | No        | `8`         | Points between items                       |
| `indent`       | number          | No        | `20`        | Bullet indent from left edge               |

##### `type: "table"`

| Field                 | Type                      | Required? | Fallback         | Notes                                                  |
|-----------------------|---------------------------|-----------|------------------|--------------------------------------------------------|
| `x`, `y`              | number                    | No        | `0`, `0`         |                                                        |
| `columns`             | array<string>             | No        | `[]`             | Header labels                                          |
| `rows`                | array<array<TableCell\|string>> | No   | `[]`             | Each row is an array of cells (string or object)       |
| `column_widths`       | array<number> (nullable)  | No        | auto             | When omitted, columns auto-size                        |
| `header_bg_color`     | hex_color                 | No        | `#2563eb`        |                                                        |
| `header_text_color`   | hex_color                 | No        | `#ffffff`        |                                                        |
| `row_bg_color`        | hex_color                 | No        | `#ffffff`        |                                                        |
| `alt_row_bg_color`    | hex_color                 | No        | `#f8f9fa`        | Zebra striping                                         |
| `text_color`          | hex_color                 | No        | `#000000`        |                                                        |
| `border_color`        | hex_color                 | No        | `#e0e0e0`        |                                                        |
| `border_width`        | number                    | No        | `1`              |                                                        |
| `font_size`           | number                    | No        | `14`             |                                                        |
| `header_font_size`    | number                    | No        | `14`             |                                                        |
| `padding`             | number                    | No        | `10`             |                                                        |
| `row_height`          | number                    | No        | `36`             |                                                        |
| `header_height`       | number                    | No        | `40`             |                                                        |

###### `TableCell` (row entries)

A cell may be a plain string (shorthand for `{ content }`) OR an object:

| Field        | Type                                   | Required? | Fallback        | Notes                                        |
|--------------|----------------------------------------|-----------|-----------------|----------------------------------------------|
| `content`    | string                                 | No        | `""`            |                                              |
| `align`      | `enum("left"\|"center"\|"right")`      | No        | `"left"`        |                                              |
| `color`      | hex_color                              | No        | table `text_color` |                                           |
| `bg_color`   | hex_color                              | No        | row bg          | Overrides zebra striping for this cell       |

##### `type: "image"`

| Field             | Type       | Required? | Fallback | Notes                                                             |
|-------------------|------------|-----------|----------|-------------------------------------------------------------------|
| `base64`          | data_url   | No        | `""`     | `data:image/...;base64,...` or raw base64                         |
| `x`, `y`          | number     | No        | `0`, `0` |                                                                   |
| `width`, `height` | number     | No        | `100`    |                                                                   |
| `maintain_aspect` | bool       | No        | `true`   | If true and only one dimension is set, scales to fit              |

##### `type: "shape"`

| Field           | Type                                                                 | Required? | Fallback     | Notes                                                                 |
|-----------------|----------------------------------------------------------------------|-----------|--------------|-----------------------------------------------------------------------|
| `shape`         | `enum("rectangle"\|"rounded_rectangle"\|"circle"\|"ellipse"\|"line")` | No      | `"rectangle"`|                                                                       |
| `x`, `y`        | number                                                               | No        | `0`, `0`     | For `circle`: centre. For `line`: start point                         |
| `width`, `height` | number                                                             | No        | `100`, `100` | For `circle`: `width` = radius. For `line`: end-offset from `x`, `y`  |
| `fill_color`    | hex_color (nullable)                                                 | No        | `null`       | When `null`, no fill                                                  |
| `stroke_color`  | hex_color                                                            | No        | `#000000`    |                                                                       |
| `stroke_width`  | number                                                               | No        | `1`          |                                                                       |
| `corner_radius` | number                                                               | No        | `0`          | Used only for `rounded_rectangle`                                     |
| `opacity`       | number                                                               | No        | `1.0`        | 0.0–1.0                                                               |

##### `type: "text_field"` and `type: "checkbox"` (fillable form fields)

A box the reader types into, or a checkbox they tick, in any PDF viewer
(Preview, Acrobat, Edge, Chrome, Firefox). Each one is written as an
AcroForm field merged with its widget annotation, listed in the catalog's
`/AcroForm /Fields`, attached to its page's `/Annots` (after any links), and
given an appearance stream, so the outlined box draws even in a viewer that
never builds appearances itself. Read the values back with
`zigpdf_read_form_fields` (see **Reading filled forms** below).

Every entry is type-checked: a value of the wrong JSON type, or an unknown
`align`, fails the whole document (`InvalidFormFieldElement`) rather than
being ignored.

| Field              | Type                              | Required? | Fallback                     | Notes                                                                 |
|--------------------|-----------------------------------|-----------|------------------------------|-----------------------------------------------------------------------|
| `name`             | string                            | **Yes**   | —                            | The key the value is read back under. Unique in the document; no `.` (PDF joins nested names with it). Missing: `FormFieldNameEmpty`; repeated: `DuplicateFormFieldName` |
| `x`, `y`           | number                            | No        | `0`, `0`                     | Top-left corner, like every element                                   |
| `width`, `height`  | number                            | No        | text `120`×`18`, checkbox `12`×`12` | Must be > 0 (`FormFieldRectInvalid`)                           |
| `value`            | string                            | No        | `""`                         | Text field only: what it opens with (`/V` and `/DV`). Empty is a blank box with no `/V` |
| `checked`          | bool                              | No        | `false`                      | Checkbox only: opens ticked (`/V /Yes`, else `/V /Off`)               |
| `font_size`        | number                            | No        | `10`                         | Text field. `0` lets the viewer fit text to the box; the drawn value is then sized to the height (4–12 pt) |
| `text_color`       | hex_color                         | No        | `#000000`                    | Typed text, and a checkbox's tick                                     |
| `align`            | `enum("left"\|"center"\|"right")` | No        | `"left"`                     | Text field (`/Q`)                                                     |
| `multiline`        | bool                              | No        | `false`                      | Text field: accepts several lines; the value wraps inside the box     |
| `max_length`       | number                            | No        | `0`                          | Text field: maximum characters (`/MaxLen`); `0` is no limit. Whole number 0–1,000,000 |
| `border_color`     | hex_color (nullable)              | No        | `#666666`                    | Outline (`/MK /BC`). `null`: no outline                               |
| `border_width`     | number                            | No        | `1`                          | Points                                                                |
| `background_color` | hex_color (nullable)              | No        | `null`                       | Fill behind the field (`/MK /BG`). `null`: transparent                |
| `tooltip`          | string                            | No        | `""`                         | Shown on hover and read as the field's accessible name (`/TU`)        |
| `read_only`        | bool                              | No        | `false`                      | Field flag ReadOnly                                                   |
| `required`         | bool                              | No        | `false`                      | Field flag Required                                                   |

```json
{ "page_size": { "width": 595, "height": 842 },
  "pages": [ { "elements": [
    { "type": "text", "content": "Circuit 3 Zs (ohms)", "x": 40, "y": 100, "font_size": 10 },
    { "type": "text_field", "name": "c3_zs", "x": 200, "y": 88, "width": 80, "height": 16,
      "border_color": "#d32f2f", "background_color": "#fff5f5", "tooltip": "Circuit 3 Zs (ohms)" },
    { "type": "text", "content": "RCD tested", "x": 40, "y": 150, "font_size": 10 },
    { "type": "checkbox", "name": "rcd_tested", "x": 200, "y": 139, "width": 14, "height": 14 },
    { "type": "text_field", "name": "remarks", "x": 200, "y": 215, "width": 300, "height": 60,
      "multiline": true, "font_size": 9 }
  ] } ] }
```

Text is stored as UTF-16BE when it is not ASCII, so `/V` keeps any
character; the drawn appearance uses Helvetica with WinAnsiEncoding, so a
character outside WinAnsi (Ł, Cyrillic, CJK, emoji) draws as `?` until the
viewer redraws the field. Fields work in encrypted documents: names, values
and appearance streams are encrypted with the rest.

From Zig, `PdfDocument.addFormField(document.FormField{ … })` takes the same
settings with a PDF-space rectangle (origin bottom-left) and an explicit
`page` index.

### UI gap (presentation)

- **No Svelte builder UI exists** for presentation/canvas. Users reach it only via the raw JSON editor panel in ZigPdfView or by programmatic Rust code
- **No Rust serializer** — there is no `presentation_serializer.rs` that maps `QuoteWithDetails` → presentation JSON. The existing `buildPresentationJson(data)` in `ZigPdfView.svelte` is a client-side remapping and produces only a specific "pitch-deck" shape
- `default_font_size` / `default_text_color` / `default_background` — accepted but the builder never populates them; elements provide their own values
- Table rendering support is partial and not fully documented; treat as experimental

---

## Reading filled forms: `zigpdf_read_form_fields`

**Entry points**: `zigpdf_read_form_fields(pdf, pdf_len, out_len)` in the C
library (`include/zigpdf.h`), `zigpdf.wasm` and `zigpdf_web.wasm`; the CLI
verb `pdf-gen form-fields <in.pdf>`; `readFormFields` /
`readFormFieldsJson` from the Zig module (`pdf_form_reader.zig`).

PDF bytes in, one JSON object out, keyed by each field's fully qualified
name (nested partial names joined with `.`), in document order:

```json
{"c3_zs":"0.42","c3_r1r2":"0.35","rcd_tested":true,"ir_ok":false,
 "remarks":"Re-tested after repair.\nAll readings within limits.",
 "phase":"three","tests":["IR","RCD"]}
```

| Field type                        | JSON value                                                                  |
|-----------------------------------|-----------------------------------------------------------------------------|
| Text (`/FT /Tx`)                  | string: its `/V`. Left out when there is no `/V`; an empty `/V` is `""`     |
| Checkbox (`/FT /Btn`)             | `true` when `/V` names a state other than `Off`; `false` otherwise, including no `/V` |
| Radio group (`/Btn`, Radio flag)  | string: the chosen option (through `/Opt` when the states are positions). Left out when none is chosen |
| Choice (`/FT /Ch`)                | string, or an array for a multi-select list                                 |
| Push button, signature            | left out                                                                    |

Free with `zigpdf_free`. On failure it returns NULL / 0 and
`zigpdf_get_error()` names the error: `NotAPdf`, `EncryptedUnsupported`, …

It reads files saved by other software: incremental updates (the newest
revision of each object wins), cross-reference streams, object streams, a
damaged xref (rebuilt by scanning), and encryption that opens with an empty
user password (RC4, AES-128, AES-256). Text comes back as UTF-8 from
UTF-16BE, UTF-8 (PDF 2.0) or PDFDocEncoding strings. A field missing from
`/AcroForm /Fields` is still found through its page's widget annotations.

The checkbox rule follows the PDF specification, and matters for macOS
Preview: Preview (PDFKit) saves a ticked box as `/V (Yes)` (a string) and an
unticked one by removing `/V`, leaving the widget's `/AS` at its old state.
`/AS` is therefore never consulted.

**Not supported**: documents that need a real (non-empty) user password;
XFA forms (only AcroForm is read; an XFA-only form returns `{}`); rich-text
formatting (a rich-text value is returned as its plain `/V`); a checkbox's
export value (it is `true`/`false`); the field type of an empty text field
(it is left out, not listed as blank).

Tests: `src/pdf_form_tests.zig`. Its external anchors are PDFs filled by
PDFKit, pypdf (incremental update; AES-256) and built by pdf-lib, in
`tests/fixtures/forms/` with how each was made.

---

## Template: `proposal_legacy`

Branded first-page proposal with an accent header bar, logo, "PROPOSAL"
label, and structured sections (text / metrics / table / chart). Schema
is identical to `clean_quote` — the difference is purely in the Zig
renderer's layout.

**Entry point**: `zigpdf_generate_proposal(json, out_len)` — reachable
only via explicit `proposal_legacy` template name or the CLI
`--proposal` flag.

Refer to the **clean_quote** tables above for the full field list —
`ProposalData`, `Footer`, `Section`, `MetricItem`, `TableItem`.

### Template-specific rendering notes

- `primary_color` default is `#16a34a` (green)
- `secondary_color` default is `#1e3a2f` (dark green) — this is the company-name colour in proposal_legacy, unlike clean_quote where it's unused
- `company_logo_base64` IS rendered top-left (unlike clean_quote)
- `property_image_base64` IS rendered centred below the header (unlike clean_quote)
- `footer.phone`, `footer.email` and `footer.website` are drawn centred in the footer bar as `phone  |  email  |  website`
- `chart_spec` (`chart_type` `pie`/`donut`/`bar`/`progress`) is drawn as a vector chart
- Text is drawn in Helvetica's WinAnsiEncoding: `£ € – — ‘ ’ “ ” • …` and the
  Latin-1 range draw as themselves; `✓ ✔ ☑ ✅` draw as a stroked tick; a few
  common symbols outside WinAnsi draw as their nearest form (`→` `->`, `≥`
  `>=`, `₂` `2`, `−` `-`, `★` `*`, typographic spaces as a space); any other
  character is left out. Nothing is drawn as `?` (`proposal.drawableText`)
- A text-section paragraph opening `- ` or `• ` is a bullet item (`•`); one
  opening `✓ ` is a ticked item; both hang-indent their wrapped lines
- Money reads `£1,234.50`: grouped thousands, two decimals rounded half away
  from zero, `-£` for a negative figure

### UI gap (proposal_legacy)

- No direct Svelte UI today. The CLI accepts it via `pdf-gen --proposal input.json out.pdf`; a legacy demo fixture exists inside `proposal.zig` but no production caller uses this template

---

## Routing matrix

| Template name (API) | FFI function                          | Zig module         | Svelte builder?                              | Rust serializer?                 |
|---------------------|---------------------------------------|--------------------|----------------------------------------------|----------------------------------|
| `invoice`           | `zigpdf_generate_invoice`             | `invoice.zig`      | ✓ primary path via inline `json!{}`          | ✗ (inline in `commands.rs`)      |
| `clean_quote`       | `zigpdf_generate_clean_quote`         | `clean_quote.zig`  | ✓ `remapToSections(invoiceData)`             | ✗                                |
| `letter_quote`      | `zigpdf_generate_letter_quote`        | `letter_quote.zig` | ✓ `buildLetterQuotePayload(invoiceData)`     | ✓ `letter_quote_serializer.rs`   |
| `proposal`          | `zigpdf_generate_presentation`        | `presentation.zig` | ✓ `buildPresentationJson(invoiceData)`       | ✗                                |
| `proposal_legacy`   | `zigpdf_generate_proposal`            | `proposal.zig`     | ✗ (CLI / demo fixture only)                  | ✗                                |
| `letter`            | `zigpdf_generate_letter`              | `letter.zig`       | ✗ (JSON / CLI / WASM)                        | ✗                                |
| `legend_letter`     | `zigpdf_generate_legend_letter`       | `legend_letter.zig`| ✗ (JSON / CLI / WASM)                        | ✗                                |
| `solar_letter`      | `zigpdf_generate_solar_letter`        | `solar_letter.zig` | ✗ (JSON / CLI / WASM)                        | ✗                                |
| Word → letter       | `zigpdf_docx_to_letter`               | `docx_bridge.zig`  | ✗ (CLI / WASM)                               | ✗                                |
| Word → template     | `zigpdf_docx_to_legend_template`      | `docx_bridge.zig`  | ✗ (CLI / WASM)                               | ✗                                |
| legend letter → Word| `zigpdf_legend_letter_to_docx`        | `docx_bridge.zig`  | ✗ (CLI / WASM)                               | ✗                                |
| filled form → JSON  | `zigpdf_read_form_fields`             | `pdf_form_reader.zig` | ✗ (CLI / WASM)                            | ✗                                |

## Implementation priority for the templateData refactor

Based on the UI-gap findings above, when `invoiceData.templateData` is
introduced as a discriminated union, these are the highest-value
per-template fields to author explicitly:

**letter_quote** — most leverage because currently-auto-derived blocks
are imprecise:

- `subtitle` override (`PRESUPUESTO ESTIMADO` / `ESTIMATE` / custom)
- `project_label` + `project_description` separation
- Separate `terms` textarea rendered as its own block (currently collapsed into `notes`)
- Multi-section item grouping (`sections[]` with distinct headings)
- Explicit inline `**bold**` authoring hint in the UI

**clean_quote** — smaller gap but important for consultants:

- `footer.dashboard_url` + `footer.dashboard_text` (QR code generation)
- Per-section `heading` override (detect "Next Steps" / "What's Included" triggers)
- Bullet content support in text sections

**invoice** — lowest priority; most fields either defaulted correctly or
belong in settings:

- `display_mode: "blackbox"` toggle (single-line summary mode)
- `payment_button_*` clickable PDF button config
- `verifactu_*` surfaced only when the quote has VeriFactu data

**proposal** (→ presentation) — deliberately deferred; canvas builder is
a separate UX problem:

- Consider a `presentation_serializer.rs` to map `QuoteWithDetails` →
  canned slides (title / stats / pricing / CTA) rather than expecting
  users to author elements directly

## Structured-editor follow-ups (out of scope for the immediate refactor)

The following fields would benefit from richer-than-textarea editing, in
rough priority order:

1. `letter_quote.pages[].blocks[]` — a typed-block editor (heading /
   paragraph / bullets) replacing the split-on-`\n\n` heuristic
2. `letter_quote.pages[].sections[]` — category-grouping UI for line
   items (per-section heading + drag-assign items)
3. `presentation.pages[].elements[]` — a canvas/form editor for
   positioned elements (entirely separate UX problem — likely a
   dedicated builder component)
4. Inline `**bold**` rich-text editing — low priority; textarea with
   documented markers works fine until it doesn't

These are all UI swaps on existing schema, not schema changes — they can
land incrementally after the discriminated-union refactor without
re-breaking anything.

## Update policy

- **Zig renderer source is the truth.** When this doc and a parser
  disagree, the parser wins. Patch the doc; don't patch the parser to
  match the doc.
- **One-doc-to-rule-them-all.** The ensure-drift-visible invariant is
  that Rust serializers, Svelte builders, and Next.js types ALL point
  at this doc. When adding a field to any of those, check this doc
  first. When adding a field to the Zig parser, update this doc in the
  same commit.
- **Conventions in the table matter.** "No fallback" means the renderer
  falls back to `null` / empty. "derived" means the parser computes a
  value from other fields. "unsupported" means the parser accepts the
  field but the renderer silently drops or degrades it.
