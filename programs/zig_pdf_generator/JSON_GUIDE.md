# Zig PDF Generator - JSON Schema Guide

Generate professional invoices, quotes, contracts, and documents by providing structured JSON data. This guide enables AI systems to produce valid JSON in a single request.

## Quick Start

```bash
# Generate invoice from JSON file
pdf-gen invoice.json output.pdf

# Generate from stdin
echo '{"company_name":"Acme","items":[...],"total":100}' | pdf-gen --stdin output.pdf

# Generate demo invoice
pdf-gen --demo demo.pdf

# Generate contract from JSON file
pdf-gen --contract contract.json output.pdf

# Generate demo contract
pdf-gen --demo-contract demo_contract.pdf
```

## Complete JSON Schema

```json
{
  "document_type": "invoice",
  "company_name": "Your Company Ltd",
  "company_address": "123 Business Street\nLondon, UK\nEC1A 1BB",
  "company_vat": "GB123456789",
  "company_logo_base64": null,

  "client_name": "Client Name",
  "client_address": "456 Client Road\nManchester, UK",
  "client_vat": "GB987654321",

  "invoice_number": "INV-2024-001",
  "invoice_date": "2024-01-09",
  "due_date": "2024-02-09",

  "display_mode": "itemized",
  "items": [
    {
      "description": "Product or service description",
      "quantity": 10,
      "unit_price": 25.00,
      "total": 250.00
    }
  ],

  "subtotal": 250.00,
  "tax_rate": 0.20,
  "tax_amount": 50.00,
  "total": 300.00,

  "notes": "Thank you for your business",
  "payment_terms": "Payment due within 30 days",

  "primary_color": "#b39a7d",
  "secondary_color": "#2c3e50"
}
```

## Field Reference

### Preset (start here)

A bare payload renders the plain template. `preset` is a single word that
turns on a whole house look, so you do not have to know which switch does
what:

```json
{ "preset": "receipt", "company_name": "Lutuno", "items": [ ... ] }
```

One schema drives every transactional document. Three independent choices
make a document:

- **What it says** — a *document preset*: `quote`, `invoice`, `receipt` or
  `custom` (any title and number label: estimate, proforma, credit note,
  purchase order, statement).
- **How it looks** — a *visual style*, `style` (or its synonym `theme`):
  `classic`, `squircle`, `glass`, `minimal`, `letterhead`. Every style works
  with every preset and uses your `primary_color`, `secondary_color`,
  `title_color` and logo.
- **What is shown** — *block toggles* (`show_client`, `show_bank_details`,
  `show_qty_columns`, `show_tax`, `show_signature`), defaulted by the preset.

```json
{ "preset": "quote", "style": "letterhead", "company_name": "Example Ltd", "items": [ ... ] }
```

| `preset` | Sets |
|----------|------|
| `"quote"`      | `document_type:"quote"` (QUOTE, `Quote #:`, `Valid Until:`), `show_bank_details:false` |
| `"invoice"`    | `document_type:"invoice"` (INVOICE, `Invoice #:`, `Due Date:`), `show_bank_details:true` |
| `"receipt"`    | `document_type:"receipt"` (RECEIPT title, `Receipt #:` label), `show_tax:false` (no Subtotal/Tax rows), `show_branding:false`, `show_bank_details:false`. Any `style` applies |
| `"custom"`     | `document_type:"custom"` (title `DOCUMENT`, label `Reference:` unless you set `title` / `number_label`) |
| `"classic"`    | `theme:"classic"` |
| `"squircle"`   | `theme:"squircle"` (rounded FROM / BILL TO cards, rounded table container and TOTAL chip), `table_style:"bands"` |
| `"glass"`      | `theme:"glass"` (squircle's shapes as translucent panels with a sheen, over a soft wash of `primary_color`) |
| `"letterhead"` | `theme:"letterhead"` |
| `"minimal"`    | `table_style:"minimal"` (no row fills, one rule under the header), `show_branding:false` — the classic layout with a rule-only table. For the Minimal **style**, use `"style":"minimal"` |

`preset` takes one word; pick the document with `preset` and the look with
`style`.

Everything a preset sets is a **default**. Name the same key yourself and
yours wins — `{"preset":"squircle","table_style":"boxes"}` gives you the
squircle theme with a boxed table. That is per field: overriding
`document_type` on the `receipt` preset does not bring the tax rows back.

An unrecognised preset is an error, not a silent fallback. The CLI prints
the valid set to stderr and exits 1; through FFI/WASM the generator returns
NULL and `zigpdf_get_error()` reads
`JSON parse error: unknown "preset" (valid: quote, invoice, receipt, custom, classic, squircle, glass, minimal, letterhead)`.

Omit `preset` and nothing changes — output is byte-identical to a build
without the key.

### Document Type (Required)
| Field | Type | Values | Description |
|-------|------|--------|-------------|
| `document_type` | string | `"invoice"`, `"quote"`, `"receipt"` | Sets the title word and the number label. `"receipt"` also defaults `show_tax` to `false` |
| `title` | string | any | Overrides the title word outright (statements, credit notes, purchase orders). Drawn verbatim |
| `number_label` | string | any | Overrides the reference label (`Invoice #:` / `Quote #:` / `Receipt #:`) |

### Company Information
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `company_name` | string | Yes | Your business name |
| `company_address` | string | Yes | Full address (use `\n` for line breaks) |
| `company_vat` | string | No | VAT/tax registration number; drawn as `VAT: <number>` under the company name |
| `company_logo_base64` | string | No | Base64-encoded PNG/JPEG logo. PNG transparency is preserved (RGBA, grey+alpha, palette with tRNS) |
| `logo_required` | boolean | No | `true`: make no PDF when the logo is missing or cannot be read. Otherwise the PDF is made without it, with a warning (default `false`) |

### Client Information
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `client_name` | string | Yes | Client/customer name |
| `client_address` | string | Yes | Client address (use `\n` for line breaks) |
| `client_vat` | string | No | Client VAT number; drawn under the client name |

### Document Details
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `invoice_number` | string | Yes | Unique document reference |
| `invoice_date` | string | Yes | Issue date (any format, displayed as-is) |
| `due_date` | string | No | Payment due date (a quote's validity date) |
| `due_date_label` | string | No | Label for `due_date`. Default `"Valid Until:"` on a quote (unless `labels.due_date` is set), otherwise `labels.due_date` (`"Due Date:"`) |
| `subject` | string | No | Subject line under the title in the `minimal` and `letterhead` styles (`letterhead` prefixes `labels.subject_prefix`, `"Re:"`) |

### Buyer block
| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `show_client` | bool | `true` | `false` hides the buyer. With no buyer data at all (`client_name`, `client_address`, `client_vat` empty) the block is omitted anyway: classic drops the `Bill To:` heading, squircle/glass widen the FROM card across the row |

### Line Items

#### Display Modes

The `display_mode` field chooses how `items` are drawn.

| `display_mode` | Description |
|------|-------------|
| `"itemized"` | Show full table with all items (default) |
| `"blackbox"` | Single summary line from `blackbox_description`, hides item details |

#### Itemized Mode
```json
{
  "display_mode": "itemized",
  "items": [
    {
      "description": "Consulting services - January 2024",
      "quantity": 40,
      "unit_price": 75.00,
      "total": 3000.00
    },
    {
      "description": "Software license (annual)",
      "quantity": 1,
      "unit_price": 500.00,
      "total": 500.00
    }
  ]
}
```

**Note:** Long descriptions automatically wrap within the column. No character limit.

Per-item extras and the table toggle:

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `items[].unit` | string | `""` | Unit printed after the quantity in the Qty column: `"2.5 hrs"`, `"12 m²"` |
| `items[].discount` | number | `0` | Line discount in **percent** (`10` = 10% off). Any non-zero discount adds a `Disc.` column |
| `items[].total` | number | derived | Omitted → `quantity × unit_price × (1 − discount/100)`, rounded to cents. Supplied → drawn as given |
| `items[].tax_rate` | number or `null` | document `tax_rate` | The line's own tax rate as a fraction, `0`–`1` (`0` = 0%, `0.05` = 5%, `0.2` = 20%). Omitted or `null` → the document `tax_rate`. Anything else (a string, `20`, `-0.1`) is refused with `InvalidItemTaxRate`. See **Mixed tax rates** below |
| `show_qty_columns` | bool | `true` | `false` draws Description \| Amount only — flat-rate and fixed-fee documents |

Quantities print with up to two decimals, trailing zeros trimmed (`3`, `2.5`, `0.13`).

#### Blackbox Mode
```json
{
  "display_mode": "blackbox",
  "blackbox_description": "Professional services as agreed",
  "subtotal": 3500.00
}
```

### Totals (Required)
| Field | Type | Description |
|-------|------|-------------|
| `subtotal` | number | Sum of all item totals |
| `tax_rate` | number | Tax rate as decimal (0.20 = 20%) |
| `tax_amount` | number | Calculated tax amount |
| `total` | number | Final total including tax |

Figures you supply are drawn exactly as given — even `0`. Figures you **omit**
are derived: `subtotal` = sum of the item totals; `tax_amount` = `tax_rate` ×
(subtotal + adjustments), `0` when `show_tax` is false; `total` = subtotal +
adjustments + tax − IRPF. When items carry their own `tax_rate` and resolve to
more than one rate, the totals are worked per rate instead (see **Mixed tax
rates**).

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `adjustments` | array of `{label, amount}` | `[]` | Rows between Subtotal and Tax — `{"label":"Shipping","amount":12.5}`, `{"label":"Deposit","amount":-200}`. Part of the taxable base when the tax is derived. Capped at 50 |
| `amount_paid` | number | none | Adds `Amount Paid:` and `Balance Due:` (total − paid, never negative) rows after the TOTAL |
| `payment_date` / `payment_method` | string | `""` | Printed under the Amount Paid row (`12 Sep 2026 · Card`) |
| `paid_stamp` | bool | auto | The PAID IN FULL mark. Auto: shown on a receipt whose balance is 0 |
| `payment_summary` | object | none | A display-only block of labelled amounts under the totals (see **Payment summary** below). Never changes the subtotal, tax, total or balance |

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `show_tax` | bool | `true`; `false` for a receipt | When `false` the Subtotal and Tax rows are suppressed and only the TOTAL bar is drawn — for a business that is not VAT-registered. Alias: `show_vat` |
| `currency_symbol` | string | `""` | Prepended to every money figure (`"£"`, `"€"`). Empty renders bare numbers |
| `number_format` | object | `{"thousands": ",", "decimal": "."}` | Money reads `£2,400.00` by default. For Spanish/German documents send `{"thousands": ".", "decimal": ","}` → `2.400,00` (quantities follow the decimal mark: `2,5 h`). `"thousands": ""` turns grouping off. Never inferred from the currency or language |
| `irpf_rate` | number | `0` | IRPF retention fraction (`0.15` → an `IRPF (15%)` row). `0` hides the row. Spanish freelancer invoices |
| `irpf_amount` | number | `0` | The absolute amount withheld — you compute it; shown as a negative row beneath Tax |

**Line items are capped at 500.** A longer `items` array is refused with
`TooManyLineItems` before anything is allocated.

### Payment summary (`payment_summary`)

For a job paid in stages: the contract, what was invoiced and paid before,
this invoice and the balance after it, set out under the totals.

```json
"payment_summary": {
  "title": "Stage payment 2 of 3: Second payment",
  "rows": [
    { "label": "Contract total", "amount": 9000.00 },
    { "label": "Invoiced before", "amount": 3600.00 },
    { "label": "Paid before", "amount": 3600.00 },
    { "label": "This invoice: Second payment (30%)", "amount": 2700.00, "bold": true },
    { "label": "Balance after this invoice", "amount": 2700.00 }
  ]
}
```

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `title` | string or `null` | none | Bold heading above the rows. Wraps across the block; past 2 lines it is cut with `...` |
| `rows` | array, 1 to 12 | required | One row each, in order. 13 or more is refused with `TooManyPaymentSummaryRows` |
| `rows[].label` | string | required | Drawn in the totals' label column. Wraps short of its own amount; past 3 lines it is cut with `...` |
| `rows[].amount` | number | required | Drawn right-aligned in the totals' money column with `currency_symbol` and `number_format`. Must be smaller in size than `1e13` |
| `rows[].bold` | bool or `null` | `false` | Sets the row's label and amount in bold |

The block is drawn after the totals (after any Amount Paid / Balance Due rows
and the pay-now button), before the bank details and the notes, in every
`style`. `squircle` frames it and `glass` sets it on a panel, both as wide as
the TOTAL chip; `classic`, `minimal` and `letterhead` rule a line over it. It
is never split: when it does not fit above the bottom margin it opens the next
page, and bank details that would sit beside the totals sit beside it there.

In `classic`, `squircle` and `glass` the label column is narrow (about 105pt
beside a `£9,000.00` amount, 160pt for the title), so a label such as `This
invoice: Second payment (30%)` takes two lines there; `minimal` and
`letterhead` fit it on one. A mixed-rate document widens that column by 50pt.

Anything else wrong in the block (not an object, `rows` missing, empty or not
an array, a row that is not an object, a `label` that is not a string, an
`amount` that is not a number or not below `1e13` in size, a `title` or `bold`
of the wrong type) is refused with `InvalidPaymentSummary`. Both refusals
happen before anything is drawn; through FFI/WASM the generator returns NULL
and `zigpdf_get_error()` reads `JSON parse error: too many
"payment_summary.rows" (max 12)` or `JSON parse error: "payment_summary":
"title"?: string, "rows": 1-12 x {"label": string, "amount": number,
"bold"?: bool}`. `"payment_summary": null` or no key at all draws nothing, and
the PDF is byte-identical to one without the key.

### Mixed tax rates (`items[].tax_rate`)

One invoice can mix rates — solar panels and batteries at 0%, an EV charger
at 20%:

```json
{
  "currency_symbol": "£",
  "tax_rate": 0.2,
  "labels": { "tax_prefix": "VAT" },
  "items": [
    { "description": "Solar panels", "quantity": 1, "unit_price": 4160, "tax_rate": 0 },
    { "description": "Battery",      "quantity": 1, "unit_price": 3800, "tax_rate": 0 },
    { "description": "EV charger",   "quantity": 1, "unit_price": 1000, "tax_rate": 0.2 }
  ]
}
```

Each line's effective rate is its own `tax_rate`, else the document
`tax_rate`; the adjustments are taxed at the document `tax_rate`. Rates are
grouped in basis points, `bp = round(rate × 10000)` (`0.2` → 2000, `0.175` →
1750). When the lines and adjustments resolve to **more than one rate** the
totals are worked in integer pence (cents):

1. Each line's net pence = `round_half_away(total × 100)`; each adjustment the
   same. A rate's net pence = the integer sum of its lines' pence, plus the
   adjustments' pence for the document rate.
2. A rate's tax pence = `(net × bp + sign(net × bp) × 5000) / 10000`, with
   truncating integer division (half away from zero): `123.50` at 5% is
   `(12350 × 500 + 5000) / 10000` = 618 → `6.18`; `20.70` at 5% → `1.04`.
3. `tax_amount` = the sum of the per-rate tax pence; `subtotal` = the sum of
   the line pence; `total` = subtotal + adjustments + tax − IRPF, all in
   pence, converted to currency units only to print.

A document whose lines and adjustments resolve to **one** rate is totalled
exactly as a document with that `tax_rate` and no `items[].tax_rate`
(`tax_amount` = rate × (subtotal + adjustments), rounded to cents), so its PDF
is byte-identical to that document's. Absent figures are derived; a figure you
supply is kept, as on any invoice. A document taxed at more than one rate,
with tax shown, draws:

- a `VAT` column in the item table (header `labels.vat_column`) with each
  line's rate (`0%`, `5%`, `17.5%`);
- one row per rate in ascending order instead of the single `Tax (x%)` row —
  `VAT 0% on £7,960.00 … £0.00`, `VAT 20% on £1,000.00 … £200.00` (the
  prefix is `labels.tax_prefix`, the word before the net is `labels.tax_on`) —
  then a `Total VAT:` row (`labels.tax_total`, default `Total <tax_prefix>:`).

Such a document is refused rather than drawn inconsistently when a supplied
figure disagrees with the per-rate breakdown by more than half a cent:
`TaxAmountMismatch` (`tax_amount` ≠ sum of the per-rate tax),
`SubtotalMismatch` (`subtotal` ≠ sum of the item totals) or `TotalMismatch`
(`total` ≠ subtotal + adjustments + tax − IRPF). Omit the figure to have it
derived. At most 8 distinct rates (`TooManyTaxRates`); a document `tax_rate`
outside `0`–`1` is refused once a line or adjustment uses it
(`InvalidTaxRate`). Each refusal returns NULL with the reason in
`zigpdf_get_error()`, e.g. `JSON parse error: "tax_amount" is not the sum of
the per-rate tax (omit it to derive it)`.

A one-rate document draws the single `Tax (x%)` row naming that rate.
`show_tax: false` still suppresses every tax row and the rate column. A
`blackbox` document draws the per-rate rows but no column.

### Optional Sections
| Field | Type | Description |
|-------|------|-------------|
| `notes` | string | Displayed under "Notes:" heading. Auto-wraps. |
| `payment_terms` | string | Displayed under "Payment Terms:" heading. Auto-wraps. |

Both honour `\n` line breaks (a blank line between paragraphs is kept).

### Bank details
| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `bank_details` | object | `{}` | `account_name`, `bank_name`, `sort_code`, `account_number`, `iban`, `bic` (alias `swift`), `reference` — each optional; drawn as a labelled text block (beside the totals when there is room). Separate from the image-only `qr_mode:"bank_details"` |
| `show_bank_details` | bool | `true`; `false` for quotes and receipts | Toggle for that block |

### Signature
| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `show_signature` | bool | `false` | Draws a signature block: heading, signature line, name, title |
| `signature_name` / `signature_title` | string | `""` | Printed under the line |
| `signature_image_base64` | data_url | none | Signature image placed on the line; PNG transparency is kept |

### Styling Options
| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `primary_color` | hex string | `"#b39a7d"` | Header bars, accents (gold) |
| `secondary_color` | hex string | `"#2c3e50"` | Section headers (dark blue) |
| `title_color` | hex string | inherits `primary_color` | Document title colour. Set it only to break away from the brand colour |
| `company_name_color` | hex string | `"#1a1a1a"` | Company name color |
| `font_family` | string | `"Helvetica"` | `"Helvetica"`, `"Times"`, `"Courier"` |
| `template_style` | string | `"professional"` | `"professional"`, `"modern"`, `"classic"`, `"creative"` — cosmetic; only `professional` is rendered today |
| `style` / `theme` | string | `"classic"` | Whole-document look (`style` wins if both are set): `"classic"` (original flat layout), `"squircle"` (rounded FROM / BILL TO cards, rounded table container + TOTAL chip), `"glass"` (squircle's shapes as translucent panels with a top-edge sheen over a wash of `primary_color`), `"minimal"` (typography-led: no bands or cards, hairline rules, right-aligned figures, one accent from `primary_color`, logo at natural aspect), `"letterhead"` (formal letter: letterhead over a double rule, recipient address and date/reference block, title and optional `subject`, compact table, double-ruled total). `squircle`/`glass`/`minimal`/`letterhead` take over the table row treatment from `table_style`. `minimal`/`letterhead` number multi-page documents ("Page 1 of 2") and ignore `logo_x`/`logo_y`/`logo_width`/`logo_height`/`logo_inline` |
| `table_style` | string | `"bands"` | Items table: `"bands"` = alternating row fill, `"boxes"` = bordered header + per-row borders (Spanish-invoice grid), `"minimal"` = no fills, one rule under the header |
| `show_branding` | bool | `true` | The "Generated by Quantify" footer link |
| `branding_url` | string | marketing URL | Where that footer link points |
| `show_crypto_identicons` | bool | `false` | Draw blockie identicons beside wallet addresses |

### Logo Placement
| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `logo_x` | number | 40 | X position in points |
| `logo_y` | number | 750 | Y position in points |
| `logo_width` | number | 80 | Width in points |
| `logo_height` | number | 50 | Height in points |
| `logo_inline` | bool | `false` | Draw the logo as a square lockup immediately left of the company name (which indents past it), using `logo_width` as the side — instead of at the absolute `logo_x`/`logo_y` |
| `logo_banner` | bool | `false` | The logo **is** the identity block: drawn at `logo_width` x `logo_height` top-left with the company-name text suppressed (the banner usually contains it). Wins over `logo_inline` |
| `logo_link_url` | string | none | Makes the logo clickable — a link annotation over its drawn bounds |

### Pay-now Button (Totals Area)

A single prominent button directly under the TOTAL (or Balance Due), filled with `primary_color`, label in black or white for contrast, rounded in `squircle`/`glass` and square in `classic`/`minimal`/`letterhead`. A link annotation covers the button exactly and the URL is printed underneath (shortened with `...` when too long) so printed copies still carry it.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `pay_now_url` | string | null | Absolute `http://` or `https://` URL; any other value draws nothing |
| `pay_now_label` | string | `"Pay now"` | Button text |
| `pay_now_note` | string | none | Small line under the button (e.g. `"Card, Apple Pay, Google Pay"`) |

Not drawn for `document_type: "quote"`, under a PAID IN FULL mark, or when `amount_paid` covers the total.

### Payment Button (Clickable Link)

Add a clickable payment button to your invoice that opens a URL when clicked. Works with any payment provider (Stripe, PayPal, GoCardless, etc.) or any URL.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `payment_button_url` | string | null | Payment/checkout URL (required to show button) |
| `payment_button_label` | string | `"Pay Now"` | Button text |
| `payment_button_color` | hex string | `"#635BFF"` | Button background color (Stripe purple) |
| `payment_button_text_color` | hex string | `"#FFFFFF"` | Button text color (white) |

**Example - Stripe Checkout:**
```json
{
  "payment_button_url": "https://checkout.stripe.com/pay/cs_live_abc123",
  "payment_button_label": "Pay £500.00",
  "payment_button_color": "#635BFF"
}
```

**Example - PayPal:**
```json
{
  "payment_button_url": "https://www.paypal.com/paypalme/yourname/500",
  "payment_button_label": "Pay with PayPal",
  "payment_button_color": "#0070BA"
}
```

**Example - GoCardless:**
```json
{
  "payment_button_url": "https://pay.gocardless.com/flow/RE000123",
  "payment_button_label": "Set Up Direct Debit",
  "payment_button_color": "#00C389"
}
```

**Two or more buttons — `payment_buttons[]`:**

```json
{
  "payment_buttons": [
    { "label": "Pay by Card", "url": "https://checkout.stripe.com/pay/cs_live_abc123", "color": "#635BFF", "text_color": "#FFFFFF" },
    { "label": "PayPal",      "url": "https://www.paypal.com/paypalme/yourname/500",   "color": "#0070BA", "text_color": "#FFFFFF" }
  ]
}
```

Each entry renders as its own clickable button. Per-entry defaults are the
same as the single-button fields (`"Pay Now"`, `#635BFF`, `#FFFFFF`), and any
field you leave out takes them. A non-empty `payment_buttons` **takes
precedence** over `payment_button_url` and friends; leave it out (or empty)
and the single-button fields are used, so existing payloads are unaffected.

**Notes:**
- Button appears automatically when `payment_button_url` is provided
- When a QR code is present, the button appears to the left of the QR code
- Without a QR code, the button appears standalone in the footer area
- The button is a real PDF link annotation - clicking it opens the URL
- Works on desktop PDF readers and mobile devices

---

## QR Code Options

### QR Mode Types

`qr_mode` (default `"none"`) chooses the caption and footer strap-line;
`qr_base64` supplies the image, and `qr_label` overrides the caption.

| `qr_mode` | Label Shown | Use Case |
|------|-------------|----------|
| `"none"` | — | No QR code |
| `"payment_link"` | "Scan to Pay" | Stripe/payment URL |
| `"bank_details"` | "Bank Details" | UK Faster Payments |
| `"verification"` | "Verify Invoice" | Hosted verification link |
| `"verifactu"` | "VeriFactu" | Spanish tax compliance |
| `"crypto"` | "Pay with [Network]" | Cryptocurrency payment |

**Only `"crypto"` draws its own QR.** For that mode the generator encodes the
payment URI from `crypto_wallet` + `crypto_amount` and renders the QR itself,
so you supply no image. Every other mode renders the image you hand it in
`qr_base64` and draws nothing at all if that key is absent — the mode by
itself only chooses the caption and the footer strap-line.

`"payment"`, `"bank"`, `"verify"` and `"cryptocurrency"` are accepted as
aliases for `"payment_link"`, `"bank_details"`, `"verification"` and
`"crypto"`. Anything unrecognised falls back to `"none"`.

### Basic QR Code (from base64 image)
```json
{
  "qr_mode": "payment_link",
  "qr_base64": "iVBORw0KGgoAAAANSUhEUgAA...",
  "qr_label": "Scan to Pay Online"
}
```

### Cryptocurrency Payment QR
The generator automatically creates a QR code with the payment URI:

```json
{
  "qr_mode": "crypto",
  "crypto_wallet": "bc1qxy2kgdygjrsqtzq2n0yrf2493p83kkfjhx0wlh",
  "crypto_network": "bitcoin",
  "crypto_amount": 0.005,
  "show_crypto_identicons": true
}
```

#### Supported Networks
| Network | Symbol | URI Scheme |
|---------|--------|------------|
| `"bitcoin"` | BTC | `bitcoin:` |
| `"ethereum"` | ETH | `ethereum:` |
| `"polygon"` | MATIC | `polygon:` |
| `"litecoin"` | LTC | `litecoin:` |
| `"solana"` | SOL | `solana:` |
| `"tron"` | TRX | `tron:` |
| `"dogecoin"` | DOGE | `dogecoin:` |
| `"cardano"` | ADA | `cardano:` |
| `"xrp"` | XRP | `xrp:` |
| `"bnb"` | BNB | `bnb:` |
| `"usdt"` | USDT | `usdt:` |
| `"usdc"` | USDC | `usdc:` |
| `"lightning"` | BTC | `lightning:` |

### VeriFactu (Spanish Tax Compliance)
```json
{
  "qr_mode": "verifactu",
  "qr_base64": "...",
  "verifactu_hash": "ABC123DEF456...",
  "verifactu_series": "A",
  "verifactu_nif": "B12345678",
  "verifactu_timestamp": "2024-01-09T10:30:00Z"
}
```

---

## Non-English Documents (`labels`)

Every string the template draws itself — column headings, `Bill To:`,
`Subtotal:`, the footer lines — is overridable through an optional `labels`
object. Supply any subset; each field keeps its English default otherwise.
The big title and the number label are not in here: those are the top-level
`title` and `number_label`.

```json
{
  "labels": {
    "bill_to": "Facturar a",
    "description": "Descripción",
    "quantity": "Cant.",
    "unit_price": "Precio",
    "line_total": "Total",
    "subtotal": "Base imponible:",
    "tax_prefix": "IVA",
    "total": "TOTAL:",
    "notes": "Notas:",
    "thank_you": "Gracias por su confianza"
  }
}
```

| Group | Field | Default |
|-------|-------|---------|
| Meta rows | `date` | `"Date:"` |
|  | `due_date` | `"Due Date:"` |
| Party blocks | `bill_to` | `"Bill To:"` |
|  | `from_card` | `"FROM"` |
|  | `bill_to_card` | `"BILL TO"` |
|  | `vat_prefix` | `"VAT"` |
| Items-table headers | `description` | `"Description"` |
|  | `quantity` | `"Qty"` |
|  | `unit_price` | `"Unit Price"` |
|  | `line_total` | `"Total"` |
| Totals | `subtotal` | `"Subtotal:"` |
|  | `tax_prefix` | `"Tax"` |
|  | `vat_column` | `"VAT"` (rate column, mixed-rate documents) |
|  | `tax_on` | `"on"` (`VAT 20% on £1,000.00`) |
|  | `tax_total` | `""` → `"Total <tax_prefix>:"` |
|  | `total` | `"TOTAL:"` |
| Footer sections | `notes` | `"Notes:"` |
|  | `payment_terms` | `"Payment Terms:"` |
|  | `click_to_pay` | `"Click to Pay Online"` |
| QR captions | `scan_to_pay` | `"Scan to Pay"` |
|  | `bank_details` | `"Bank Details"` |
|  | `verify_invoice` | `"Verify Invoice"` |
| Footer strap-lines | `footer_scan_to_pay` | `"Scan QR to Pay Online"` |
|  | `footer_bank_details` | `"Bank Transfer Details Above"` |
|  | `footer_verify` | `"Scan to Verify Invoice"` |
|  | `footer_verifactu` | `"VeriFactu Compliant Invoice"` |
|  | `thank_you` | `"Thank you for your business"` |
| Document system | `valid_until` | `"Valid Until:"` (quote due-date label) |
|  | `amount` | `"Amount"` (total column when `show_qty_columns:false`) |
|  | `discount` | `"Disc."` |
|  | `amount_paid` | `"Amount Paid:"` |
|  | `balance_due` | `"Balance Due:"` |
|  | `payment` | `"Payment"` (minimal header column on a receipt without a buyer) |
|  | `paid_in_full` | `"PAID IN FULL"` |
|  | `account_name` / `bank_name` / `sort_code` / `account_number` / `iban` / `bic` / `payment_reference` | `"Account name"` / `"Bank"` / `"Sort code"` / `"Account no."` / `"IBAN"` / `"BIC / SWIFT"` / `"Reference"` |
|  | `signature` | `"Authorised signature"` |
|  | `subject_prefix` | `"Re:"` |
|  | `page` / `page_of` | `"Page"` / `"of"` (minimal/letterhead page footer) |

`tax_prefix` has the percentage appended (`"IVA"` renders as `IVA (21%):`),
and `vat_prefix` prefixes both identity lines (`VAT: GB123456789`).
`from_card` / `bill_to_card` are only drawn by the `squircle` and `glass`
themes (`bill_to_card` also heads the buyer column in `minimal`); `bill_to` is
the classic layout's heading. The `minimal` and `letterhead` styles draw
labels without their trailing colon, and `minimal` sets its small headings in
capitals.

---

## Password-Protected PDFs

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `password` | string | `""` | When set, the PDF is AES-256 encrypted (`/V5 /R6`) and needs this to open |
| `owner_password` | string | = `password` | Permissions password; falls back to `password` when blank |

**Native and CLI**: works as written; the key material comes from the OS
CSPRNG.

**WASI WASM** (`zig build wasm`): call the host-seeded
`zigpdf_generate_invoice_encrypted` export and pass 32 bytes of
`crypto.getRandomValues` — the plain export has no entropy source.

**Browser WASM** (`zig build wasm-web`): **not available.** That build
exports the plain generators only — there is no
`zigpdf_generate_invoice_encrypted`. A `password` in the JSON does not
produce a weakly-keyed file; the call fails with
`PDF generation error: InsecureSeed`. Encrypt server-side.

---

## Complete Examples

### Standard Invoice
```json
{
  "document_type": "invoice",
  "company_name": "Smith Plumbing Services",
  "company_address": "45 Trade Street\nBirmingham\nB1 2AB",
  "company_vat": "GB123456789",
  "client_name": "Mrs. Jane Wilson",
  "client_address": "12 Residential Lane\nCoventry\nCV1 3CD",
  "invoice_number": "INV-2024-0042",
  "invoice_date": "9 January 2024",
  "due_date": "9 February 2024",
  "display_mode": "itemized",
  "items": [
    {
      "description": "Emergency callout - blocked drain",
      "quantity": 1,
      "unit_price": 85.00,
      "total": 85.00
    },
    {
      "description": "Labour: Clear blockage and inspect pipework (2 hours)",
      "quantity": 2,
      "unit_price": 45.00,
      "total": 90.00
    },
    {
      "description": "Replacement P-trap and fittings",
      "quantity": 1,
      "unit_price": 28.50,
      "total": 28.50
    }
  ],
  "subtotal": 203.50,
  "tax_rate": 0.20,
  "tax_amount": 40.70,
  "total": 244.20,
  "notes": "Work completed on site. 12-month warranty on parts fitted. Please retain this invoice for your records.",
  "payment_terms": "Bank transfer within 14 days. Sort: 12-34-56 Acc: 12345678 Ref: INV-2024-0042",
  "primary_color": "#2563eb",
  "secondary_color": "#1e40af"
}
```

### Quote/Estimate
```json
{
  "document_type": "quote",
  "company_name": "Digital Solutions Agency",
  "company_address": "100 Tech Park\nManchester\nM1 1AA",
  "client_name": "Startup Innovations Ltd",
  "client_address": "50 Enterprise Way\nLeeds\nLS1 1BB",
  "invoice_number": "QUO-2024-015",
  "invoice_date": "9 January 2024",
  "due_date": "Valid until 9 February 2024",
  "display_mode": "itemized",
  "items": [
    {
      "description": "Website design and development - responsive 5-page site with CMS integration, contact forms, and SEO optimization",
      "quantity": 1,
      "unit_price": 2500.00,
      "total": 2500.00
    },
    {
      "description": "Logo design package - 3 concepts with 2 revision rounds",
      "quantity": 1,
      "unit_price": 450.00,
      "total": 450.00
    },
    {
      "description": "12-month hosting and maintenance",
      "quantity": 12,
      "unit_price": 25.00,
      "total": 300.00
    }
  ],
  "subtotal": 3250.00,
  "tax_rate": 0.20,
  "tax_amount": 650.00,
  "total": 3900.00,
  "notes": "50% deposit required to commence work. Final payment due on project completion. Timeline: 4-6 weeks from deposit.",
  "payment_terms": "Bank transfer or card payment accepted"
}
```

### Crypto Payment Invoice
```json
{
  "document_type": "invoice",
  "company_name": "Web3 Consulting",
  "company_address": "Remote",
  "client_name": "DeFi Protocol Inc",
  "client_address": "Decentralized",
  "invoice_number": "CRYPTO-001",
  "invoice_date": "2024-01-09",
  "display_mode": "itemized",
  "items": [
    {
      "description": "Smart contract audit - 2000 lines of Solidity",
      "quantity": 1,
      "unit_price": 5000.00,
      "total": 5000.00
    }
  ],
  "subtotal": 5000.00,
  "tax_rate": 0,
  "tax_amount": 0,
  "total": 5000.00,
  "qr_mode": "crypto",
  "crypto_wallet": "0x742d35Cc6634C0532925a3b844Bc9e7595f5bB01",
  "crypto_network": "ethereum",
  "crypto_amount": 2.5,
  "show_crypto_identicons": true,
  "notes": "Payment in ETH at current market rate. Transaction hash required for receipt.",
  "primary_color": "#627eea",
  "secondary_color": "#3c3c3d"
}
```

### Blackbox/Summary Invoice
```json
{
  "document_type": "invoice",
  "company_name": "Confidential Services Ltd",
  "company_address": "Private",
  "client_name": "Corporate Client",
  "client_address": "Disclosed separately",
  "invoice_number": "PRIV-2024-001",
  "invoice_date": "January 2024",
  "display_mode": "blackbox",
  "blackbox_description": "Professional services as per agreement dated 1st January 2024",
  "subtotal": 15000.00,
  "tax_rate": 0.20,
  "tax_amount": 3000.00,
  "total": 18000.00,
  "payment_terms": "Net 30"
}
```

### Invoice with Payment Button
```json
{
  "document_type": "invoice",
  "company_name": "Modern Agency Ltd",
  "company_address": "100 Digital Street\nLondon, UK\nEC2A 4NE",
  "company_vat": "GB123456789",
  "client_name": "Tech Startup Inc",
  "client_address": "50 Innovation Way\nManchester, M1 2AB",
  "invoice_number": "INV-2024-0099",
  "invoice_date": "12 January 2024",
  "due_date": "26 January 2024",
  "display_mode": "itemized",
  "items": [
    {
      "description": "Website redesign - full responsive site with CMS",
      "quantity": 1,
      "unit_price": 3500.00,
      "total": 3500.00
    },
    {
      "description": "Monthly hosting and maintenance",
      "quantity": 3,
      "unit_price": 150.00,
      "total": 450.00
    }
  ],
  "subtotal": 3950.00,
  "tax_rate": 0.20,
  "tax_amount": 790.00,
  "total": 4740.00,
  "notes": "Thank you for your business. Click the button below to pay securely online.",
  "payment_terms": "Payment due within 14 days",
  "payment_button_url": "https://checkout.stripe.com/pay/cs_live_example123",
  "payment_button_label": "Pay £4,740.00",
  "payment_button_color": "#635BFF",
  "primary_color": "#4f46e5",
  "secondary_color": "#1e1b4b"
}
```

---

## Contract/Document Schema

For generating contracts, agreements, and multi-section documents with variable substitution.

### Complete Contract JSON Schema

```json
{
  "document_type": "document",
  "title": "Service Agreement",
  "subtitle": "Professional Services Contract",
  "date_line": "Effective Date: January 9, 2024",
  "footer": "Page {{page_number}} of {{total_pages}}",

  "header": {
    "logo_base64": null,
    "company_name": "Your Company Ltd",
    "show_on_all_pages": true
  },

  "styling": {
    "primary_color": "#1a365d",
    "secondary_color": "#2c5282",
    "font_family": "Helvetica",
    "heading_size": 13,
    "body_size": 10,
    "line_height": 14,
    "page_margins": {
      "top": 72,
      "right": 50,
      "bottom": 72,
      "left": 50
    }
  },

  "parties": [
    {
      "role": "Service Provider",
      "name": "{{provider_name}}",
      "address": "123 Business Street\nLondon, UK",
      "identifier": "Company Reg: 12345678"
    },
    {
      "role": "Client",
      "name": "{{client_name}}",
      "address": "456 Client Road\nManchester, UK",
      "identifier": ""
    }
  ],

  "sections": [
    {
      "heading": "1. Scope of Work",
      "content": "The Provider agrees to deliver the following services:\n- Initial consultation and requirements gathering\n- Design and development of the agreed solution\n- Testing and quality assurance\n- Documentation and training"
    },
    {
      "heading": "2. Payment Terms",
      "content": "Total project value: {{project_value}}\n\nPayment schedule:\n- 50% upon signing ({{deposit_amount}})\n- 50% upon completion"
    },
    {
      "heading": "3. Timeline",
      "content": "Project commencement: {{start_date}}\nEstimated completion: {{end_date}}\n\nMilestones will be agreed in writing."
    }
  ],

  "signatures": [
    {
      "role": "For the Provider",
      "name_line": "Name: _______________________",
      "date_line": "Date: _______________________"
    },
    {
      "role": "For the Client",
      "name_line": "Name: _______________________",
      "date_line": "Date: _______________________"
    }
  ],

  "variables": {
    "provider_name": "Acme Services Ltd",
    "client_name": "Client Corporation",
    "project_value": "£10,000",
    "deposit_amount": "£5,000",
    "start_date": "15 January 2024",
    "end_date": "15 March 2024"
  }
}
```

### Contract Field Reference

#### Document Settings
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `document_type` | string | Yes | Must be `"document"` for contracts |
| `title` | string | Yes | Main document title |
| `subtitle` | string | No | Subtitle displayed below title |
| `date_line` | string | No | Date line displayed at top |
| `footer` | string | No | Footer text (supports `{{page_number}}` and `{{total_pages}}`) |

#### Header Options
| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `header.logo_base64` | string | null | PNG or JPEG as base64 or a `data:` URL, drawn at the right of the header, up to 120 by 32 points; `show_on_all_pages` applies to it. Top-level `logo_required` makes a missing or unreadable logo an error |
| `header.company_name` | string | "" | Company name in header |
| `header.show_on_all_pages` | bool | true | Show header on every page |

#### Styling Options
| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `styling.primary_color` | hex | `"#1a365d"` | Primary accent color |
| `styling.secondary_color` | hex | `"#2c5282"` | Secondary color |
| `styling.font_family` | string | `"Helvetica"` | Font family |
| `styling.heading_size` | number | 13 | Section heading font size |
| `styling.body_size` | number | 10 | Body text font size |
| `styling.line_height` | number | 14 | Line height in points |
| `styling.page_margins` | object | 72/50/72/50 | Page margins (top/right/bottom/left) |

#### Parties Array
Each party object:
| Field | Type | Description |
|-------|------|-------------|
| `role` | string | Party role (e.g., "Service Provider", "Client") |
| `name` | string | Party name (supports `{{variable}}` substitution) |
| `address` | string | Address (use `\n` for line breaks) |
| `identifier` | string | Optional identifier (company reg, etc.) |

#### Sections Array
Each section object:
| Field | Type | Description |
|-------|------|-------------|
| `heading` | string | Section heading (numbered, e.g., "1. Scope") |
| `content` | string | Section content (supports `\n` for paragraphs) |

**Bullet Points:** Lines starting with `- ` are rendered as bullet points.

#### Signatures Array
Each signature object:
| Field | Type | Description |
|-------|------|-------------|
| `role` | string | Signatory role |
| `name_line` | string | Name line text |
| `date_line` | string | Date line text |

#### Variables Object
Key-value pairs for `{{variable}}` substitution throughout the document.

### Contract Examples

#### Service Agreement
```json
{
  "document_type": "document",
  "title": "Web Development Contract",
  "subtitle": "Fixed-Price Agreement",
  "date_line": "Contract Date: {{contract_date}}",
  "parties": [
    {"role": "Developer", "name": "WebDev Studio", "address": "Tech Park, London", "identifier": ""},
    {"role": "Client", "name": "{{client_company}}", "address": "{{client_address}}", "identifier": ""}
  ],
  "sections": [
    {"heading": "1. Project Scope", "content": "Development of a responsive e-commerce website including:\n- Homepage with featured products\n- Product catalog with search and filters\n- Shopping cart and checkout\n- Admin dashboard"},
    {"heading": "2. Deliverables", "content": "- Fully functional website\n- Source code repository access\n- Documentation\n- 30-day post-launch support"},
    {"heading": "3. Payment", "content": "Total: {{total_price}}\n\n- 30% deposit: {{deposit}}\n- 40% on design approval: {{milestone_1}}\n- 30% on completion: {{final_payment}}"},
    {"heading": "4. Timeline", "content": "- Week 1-2: Design phase\n- Week 3-5: Development\n- Week 6: Testing and launch"},
    {"heading": "5. Terms", "content": "Both parties agree to the terms outlined above. Changes require written agreement."}
  ],
  "signatures": [
    {"role": "Developer", "name_line": "Name: _________________", "date_line": "Date: _________________"},
    {"role": "Client", "name_line": "Name: _________________", "date_line": "Date: _________________"}
  ],
  "variables": {
    "contract_date": "January 9, 2024",
    "client_company": "Retail Corp Ltd",
    "client_address": "High Street, Manchester",
    "total_price": "£8,500",
    "deposit": "£2,550",
    "milestone_1": "£3,400",
    "final_payment": "£2,550"
  },
  "styling": {"primary_color": "#1e40af", "secondary_color": "#3b82f6"}
}
```

#### Rental Agreement
```json
{
  "document_type": "document",
  "title": "Residential Tenancy Agreement",
  "date_line": "Commencement Date: {{start_date}}",
  "parties": [
    {"role": "Landlord", "name": "{{landlord_name}}", "address": "{{landlord_address}}", "identifier": ""},
    {"role": "Tenant", "name": "{{tenant_name}}", "address": "As per property", "identifier": ""}
  ],
  "sections": [
    {"heading": "Property", "content": "{{property_address}}"},
    {"heading": "Term", "content": "Fixed term of {{term_length}} commencing {{start_date}} and ending {{end_date}}."},
    {"heading": "Rent", "content": "Monthly rent: {{monthly_rent}}\nDue on: 1st of each month\nDeposit held: {{deposit_amount}}"},
    {"heading": "Obligations", "content": "The Tenant agrees to:\n- Pay rent on time\n- Maintain the property in good condition\n- Not sublet without permission\n- Provide reasonable notice before vacating"}
  ],
  "signatures": [
    {"role": "Landlord", "name_line": "Signature: _______________", "date_line": "Date: _______________"},
    {"role": "Tenant", "name_line": "Signature: _______________", "date_line": "Date: _______________"}
  ],
  "variables": {
    "landlord_name": "Property Holdings Ltd",
    "landlord_address": "123 Management St, London",
    "tenant_name": "John Smith",
    "property_address": "Flat 2, 45 Oak Lane\nBirmingham\nB15 2TT",
    "term_length": "12 months",
    "start_date": "1st February 2024",
    "end_date": "31st January 2025",
    "monthly_rent": "£1,200",
    "deposit_amount": "£1,200 (5 weeks)"
  }
}
```

---

## Share Certificate Schema

For generating UK-style share certificates with decorative borders, company details, and signatory blocks.

### Quick Start

```bash
# Generate share certificate from JSON
pdf-gen --certificate certificate.json output.pdf

# Generate demo certificate
pdf-gen --demo-certificate demo_cert.pdf
```

### Complete Share Certificate JSON Schema

```json
{
  "template": {
    "id": "share_certificate_uk",
    "version": "1.0.0",
    "style": {
      "border_color": "#00B5AD",
      "accent_color": "#00B5AD",
      "font_family": "Helvetica"
    }
  },

  "certificate": {
    "number": "2025-002",
    "issue_date": "2025-12-21"
  },

  "company": {
    "name": "QUANTUM ENCODING LTD",
    "registration_number": "(Company No. 12345678)",
    "registered_address": {
      "line1": "123 Tech Park",
      "line2": "Innovation Drive",
      "city": "London",
      "postcode": "EC1A 1BB",
      "country": "United Kingdom"
    },
    "logo": {
      "source": {
        "base64": {
          "data": "iVBORw0KGgo...",
          "mime_type": "image/png"
        }
      },
      "width_mm": 35,
      "height_mm": 28
    }
  },

  "holder": {
    "name": "Mr Lance John Pearson",
    "address": {
      "line1": "45 Residential Street",
      "city": "Manchester",
      "postcode": "M1 2AB",
      "country": "United Kingdom"
    }
  },

  "shares": {
    "quantity": 5,
    "quantity_words": null,
    "class": "Ordinary",
    "nominal_value": 0.01,
    "currency": "GBP",
    "paid_status": "fully paid",
    "share_numbers": {
      "from": 1,
      "to": 5
    }
  },

  "signatories": [
    {
      "role": "Director",
      "name": "James Smith",
      "date": "21 December 2025",
      "address": {
        "line1": "100 Director Lane",
        "city": "London",
        "postcode": "W1A 1AA"
      }
    },
    {
      "role": "Witness",
      "name": "Sarah Johnson",
      "date": "21 December 2025",
      "address": {
        "line1": "200 Witness Road",
        "city": "London",
        "postcode": "EC1V 9BD"
      }
    }
  ]
}
```

### Share Certificate Field Reference

#### Template Settings
| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `template.id` | string | `"share_certificate_uk"` | Template identifier |
| `template.version` | string | `"1.0.0"` | Template version |
| `template.style.border_color` | hex | `"#00B5AD"` | Decorative border color (teal) |
| `template.style.accent_color` | hex | `"#00B5AD"` | Title and accent color |
| `template.style.font_family` | string | `"Helvetica"` | Font family |

#### Certificate Information
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `certificate.number` | string | Yes | Certificate reference number |
| `certificate.issue_date` | string | Yes | Date of issue |

#### Company Information
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `company.name` | string | Yes | Full company name |
| `company.registration_number` | string | Yes | Companies House number |
| `company.registered_address` | object | Yes | Registered office address |
| `company.logo` | object | No | Company logo (base64 or path) |

#### Address Object
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `line1` | string | Yes | First line of address |
| `line2` | string | No | Second line |
| `line3` | string | No | Third line |
| `city` | string | No | City/town |
| `county` | string | No | County/region |
| `postcode` | string | Yes | Postal code |
| `country` | string | No | Country (default: "United Kingdom") |

#### Holder Information
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `holder.name` | string | Yes | Full name of shareholder |
| `holder.address` | object | Yes | Shareholder address |

#### Share Details
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `shares.quantity` | number | Yes | Number of shares |
| `shares.quantity_words` | string | No | Auto-generated if null (e.g., "FIVE") |
| `shares.class` | string | No | Share class (default: "Ordinary") |
| `shares.nominal_value` | number | Yes | Value per share (e.g., 0.01) |
| `shares.currency` | string | No | `"GBP"`, `"EUR"`, `"USD"` (default: GBP) |
| `shares.paid_status` | string | No | `"fully paid"`, `"partly paid"`, `"unpaid"` |
| `shares.share_numbers` | object | No | Optional range `{from: 1, to: 5}` |

#### Signatories Array
Each signatory object:
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `role` | string | Yes | `"Director"`, `"Secretary"`, `"Witness"`, `"Authorised Signatory"` |
| `name` | string | Yes | Signatory's full name |
| `date` | string | Yes | Date of signing |
| `address` | object | No | Signatory's address |
| `signature` | object | No | Base64-encoded signature image |

### Share Certificate Examples

#### Basic Share Certificate
```json
{
  "certificate": {
    "number": "001",
    "issue_date": "4 January 2026"
  },
  "company": {
    "name": "TECH STARTUP LTD",
    "registration_number": "(Company No. 15678901)",
    "registered_address": {
      "line1": "WeWork Building",
      "line2": "123 Innovation Street",
      "city": "London",
      "postcode": "EC2A 4NE"
    }
  },
  "holder": {
    "name": "Dr. Alice Thompson",
    "address": {
      "line1": "42 Science Park",
      "city": "Cambridge",
      "postcode": "CB2 1TN"
    }
  },
  "shares": {
    "quantity": 1000,
    "class": "Ordinary A",
    "nominal_value": 0.001,
    "currency": "GBP",
    "paid_status": "fully paid"
  },
  "signatories": [
    {
      "role": "Director",
      "name": "Bob Williams",
      "date": "4 January 2026"
    },
    {
      "role": "Secretary",
      "name": "Carol Davis",
      "date": "4 January 2026"
    }
  ]
}
```

#### Preference Shares Certificate
```json
{
  "template": {
    "style": {
      "border_color": "#2E5090",
      "accent_color": "#2E5090"
    }
  },
  "certificate": {
    "number": "PREF-2026-001",
    "issue_date": "15 February 2026"
  },
  "company": {
    "name": "INVESTMENT HOLDINGS PLC",
    "registration_number": "(Company No. 08765432)",
    "registered_address": {
      "line1": "Financial Tower",
      "line2": "1 Capital Square",
      "city": "Edinburgh",
      "postcode": "EH1 3EG",
      "country": "Scotland"
    }
  },
  "holder": {
    "name": "Venture Capital Partners LLP",
    "address": {
      "line1": "Investment House",
      "line2": "50 Fund Street",
      "city": "London",
      "postcode": "EC4M 7AN"
    }
  },
  "shares": {
    "quantity": 50000,
    "class": "Series A Preference",
    "nominal_value": 1.00,
    "currency": "GBP",
    "paid_status": "fully paid",
    "share_numbers": {
      "from": 1,
      "to": 50000
    }
  },
  "signatories": [
    {
      "role": "Director",
      "name": "Sir Richard Blackwood",
      "date": "15 February 2026",
      "address": {
        "line1": "Manor House",
        "city": "Surrey",
        "postcode": "GU1 3TY"
      }
    },
    {
      "role": "Director",
      "name": "Lady Margaret Greene",
      "date": "15 February 2026"
    }
  ]
}
```

---

## Letter Schema

`zigpdf_generate_letter` (C and WASM) / `pdf-gen --letter-md in.json out.pdf`: a letter with a Markdown body that flows across pages, a letterhead, recipient block, subject, closing and signature.

```json
{
  "company_name": "Harbourlight Joinery Ltd",
  "company_address": "Unit 4, Example Trading Estate|Anytown|ZZ9 9ZZ",
  "sender_contact": "accounts@harbourlight.example · 07700 900123",
  "date": "14 August 2026",
  "reference": "HJ-DR-0421",
  "recipient_name": "Ms Alex Morgan",
  "recipient_address": "9 Linden Road|Southgate Vale|ZZ7 1GH",
  "subject": "Payment reminder: invoice INV-1043",
  "body_markdown": "Dear Ms Morgan,\n\nOur records show...\n\n| Invoice | Amount |\n|---|---|\n| INV-1043 | £960.00 |",
  "closing": "Yours sincerely,",
  "signature_name": "Sam Hollis",
  "signature_title": "Director, Harbourlight Joinery Ltd",
  "accent_hex": "#1f4e79"
}
```

Addresses take newline- or `|`-separated lines. Every field is optional; see `ZIG_PDF_SCHEMA.md` (Template: `letter`) for the full table, background images, signature images and password protection.

### Marking text (strike-through, highlight, colour, redline)

Anywhere inline text goes in `body_markdown` (paragraphs, headings, list items, quotes, table cells), and in `zigpdf_generate_markdown`:

| Write | Renders as |
|---|---|
| `~~text~~` | struck through |
| `==text==` | yellow highlight |
| `[text]{color=red}` | coloured text |
| `[text]{bg=yellow}` | highlight in a colour of your choice |
| `[text]{color=#b91c1c bg=#fee2e2 strike underline}` | any mix of `color=`, `bg=`, `strike`, `underline` |
| `{--text--}` | deletion: red, struck through, on pale red |
| `{++text++}` | insertion: green on pale green |
| `{~~old~>new~~}` | substitution: `old` as a deletion, then `new` as an insertion |
| `{==text==}` | yellow highlight |

The last four are [CriticMarkup](https://criticmarkup.com/). A "now / should be" correction sheet is a table of them:

```json
{
  "company_name": "Harbourlight Joinery Ltd",
  "subject": "Spelling corrections",
  "body_markdown": "| Where | Now | Should be |\n|---|---|---|\n| Cover | {--Glenlea School--} | {++Glenlee School++} |\n| Page 3 | the {~~assesment~>assessment~~} date | ==check== |"
}
```

- Colours are `#rgb`, `#rrggbb`, or a name: `black`, `white`, `grey`, `red`, `green`, `blue`, `orange`, `purple`, `yellow`, `pink`, `lightred`, `lightgreen`, `lightblue`, `lightgrey`.
- Marks nest with each other and with `**bold**` / `*italic*`, up to 8 deep: `**total {--£900--} {++£960++}**`.
- `[text]{…}` with anything other than those four attributes is printed as typed. So are `==` and `~~` with a space just inside them (`a == b`).
- A backslash prints a mark character as itself: `\~~`, `\==`, `\{`, `\[`, `\*`.
- In a legend letter template, braces are doubled as for any literal brace there: `{{--text--}}`, `[text]{{color=red}}`.

## Legend Letter Schema

`zigpdf_generate_legend_letter` (C and WASM) / `pdf-gen --legend-letter in.json out.pdf`: the same letter, with the body rendered from a [zig_legend](../zig_legend/README.md) template and a typed legend. Use it for pre-constructed letters whose wording branches on an outcome, such as the debt-recovery pack in `templates/letters/`.

```json
{
  "legend_toml": "[[var]]\nname = \"DEBTOR_TYPE\"\ntype = \"enum\"\nvalues = [\"company\", \"individual\"]\nrequired = true\n...",
  "template": "Dear {SALUTATION},\n\n{?DEBTOR_TYPE=company}...{:}...{/}",
  "scenario": "individual-unpaid",
  "bindings": {
    "LETTER_DATE": "2026-08-14",
    "DAYS_OVERDUE": 14,
    "AMOUNT_OUTSTANDING": "960.00",
    "CREDITOR_ADDRESS": ["Unit 4, Example Trading Estate", "Anytown", "ZZ9 9ZZ"]
  },
  "letter": {
    "company_name": "{CREDITOR_NAME}",
    "date": "{LETTER_DATE|long}",
    "subject": "Payment reminder: invoice {INVOICE_NUMBERS}",
    "accent_hex": "#1f4e79"
  }
}
```

| Field | Required | Meaning |
|---|---|---|
| `legend_toml` | Yes | The legend (TOML): every variable's type, default, whether required, and named scenarios |
| `template` | Yes | The body template; renders to Markdown |
| `scenario` | No | A scenario from the legend supplying a set of bindings |
| `bindings` | No | Values that override the scenario and defaults. Dates are `YYYY-MM-DD`; money is a decimal string such as `"1840.00"` (no thousands separators); lists are arrays |
| `letter` | No | The `letter` fields; text fields may contain placeholders |

Values are type-checked. Any problem — an unknown scenario, a missing required variable, `"partnership"` for an enum that does not list it, `"2026-02-30"` as a date, `"1,840"` as money, a placeholder the legend does not declare, or a placeholder in the chosen branch with no value — makes the call return NULL with the reason in `zigpdf_get_error()`, e.g. `Legend letter: bindings: 'partnership' is not a value of enum 'DEBTOR_TYPE'`. A letter with an unfilled placeholder is never produced.

`zigpdf_legend_describe` (`pdf-gen --legend-describe`) returns the legend's variables and scenarios as JSON so an app can build a form; `zigpdf_legend_render_text` returns the rendered body and letter fields without making a PDF.

On the command line only, `legend_file`, `template_file` and `letter_file` may name files (relative to the input JSON) instead of inlining `legend_toml`, `template` and `letter`.

## Word Documents

libzigpdf also carries zig_docx's C API (declared in `zig_docx.h`) and three bridges between Word and letters. Full detail: `ZIG_PDF_SCHEMA.md`, "Word documents".

**Write a letter template in Word.** Type the letter with placeholders in braces — `{CLIENT_NAME}`, `{BALANCE|plain}`, `{PAY_BY|long}`, and outcome blocks `{?STATUS="paid"}` … `{:}` … `{/}` each on their own line — and save as `.docx`. Then:

```sh
pdf-gen docx-template statement.docx -o statement.template.json
```

or `zigpdf_docx_to_legend_template(docx, len, &out_len)`, which returns:

```json
{"template": "Dear {CLIENT_NAME},\n\n…",
 "placeholders": ["CLIENT_NAME", "BALANCE", "STATUS", "PAY_BY"],
 "legend_toml": "[[var]]\nname = \"CLIENT_NAME\"\ntype = \"string\"\nrequired = true\n…",
 "images": [{"name": "1-image1.png", "data": "data:image/png;base64,…"}]}
```

Placeholders survive Word splitting them across runs, bolding half of one, and autocorrecting their quotes. Review `legend_toml` (it is typed from how each placeholder is used), then render with the Legend Letter schema above, passing `template`, the legend, your `bindings`, and `images` inside `letter`.

**Lay out a Word document as a letter.** `pdf-gen docx-letter body.docx frame.json -o letter.pdf`, or `zigpdf_docx_to_letter(docx, len, frame_json_or_NULL, &out_len)`. The frame is the Letter Schema without `body_markdown`; the Word document's text, tables and pictures become the body.

**Send a legend letter as Word.** `pdf-gen --legend-letter-docx input.json letter.docx`, or `zigpdf_legend_letter_to_docx(json, &out_len)`, with the Legend Letter input. Add `"letterhead_image": "data:image/png;base64,…"` to `letter` for a picture letterhead.

Anything that is not a Word document is refused: the call returns NULL and `zigpdf_get_error()` says why, e.g. `DOCX: input is not a DOCX file (no ZIP signature)`.

## Fillable Forms

A presentation page can carry boxes the reader types into and checkboxes they tick, in any PDF viewer, and the filled-in values can be read back as JSON. Full field list: `ZIG_PDF_SCHEMA.md`, `type: "text_field"` and **Reading filled forms**.

```bash
pdf-gen --presentation review.json review.pdf     # write the form
pdf-gen form-fields filled.pdf                    # read what was typed
```

```json
{ "page_size": { "width": 595, "height": 842 },
  "pages": [ { "elements": [
    { "type": "text", "content": "Circuit 3 Zs (ohms)", "x": 40, "y": 100, "font_size": 10 },
    { "type": "text_field", "name": "c3_zs", "x": 200, "y": 88, "width": 80, "height": 16,
      "border_color": "#d32f2f", "background_color": "#fff5f5", "tooltip": "Circuit 3 Zs (ohms)" },
    { "type": "checkbox", "name": "rcd_tested", "x": 200, "y": 139, "width": 14, "height": 14 },
    { "type": "text_field", "name": "remarks", "x": 200, "y": 215, "width": 300, "height": 60,
      "multiline": true, "value": "Prefilled text the reader can change" }
  ] } ] }
```

- `name` is required, unique in the document, and contains no `.`. It is the key the value comes back under.
- `x`, `y` is the top-left corner in points, like every presentation element; `width`/`height` default to 120×18 for a text field and 12×12 for a checkbox.
- Optional: `value`, `checked`, `font_size` (0 = fit to the box), `text_color`, `align`, `multiline`, `max_length`, `border_color` (`null` for none), `border_width`, `background_color`, `tooltip`, `read_only`, `required`.

Reading the filled PDF (`zigpdf_read_form_fields(pdf, len, &out_len)`, also in both WASM modules) returns one object: a text field's typed text, a checkbox's `true`/`false`. A text field nobody filled in is left out.

```json
{"c3_zs": "0.42", "rcd_tested": true, "remarks": "Re-tested after repair."}
```

## AI Prompt Template

### For Invoices

Use this prompt to generate invoice JSON:

```
Generate a JSON invoice with these details:
- Company: [name, address, VAT if applicable]
- Client: [name, address]
- Invoice number: [number]
- Date: [date]
- Items: [list each item with description, quantity, unit price]
- Tax rate: [percentage as decimal, e.g., 0.20 for 20%]
- Notes: [any additional notes]
- Payment terms: [how/when to pay]

Calculate subtotal (sum of item totals), tax_amount (subtotal × tax_rate), and total (subtotal + tax_amount).

Output valid JSON matching the invoice schema exactly - no markdown, no comments.
```

### For Contracts

Use this prompt to generate contract JSON:

```
Generate a JSON contract with these details:
- Document title: [title]
- Parties: [list each party with role, name, address]
- Sections: [list each section with heading and content]
- Signatures: [who needs to sign]
- Variables to substitute: [list variables and their values]

Structure sections with clear headings (numbered). Use "\n" for line breaks.
Start bullet point lines with "- " for automatic bullet formatting.

Output valid JSON matching the contract schema exactly - no markdown, no comments.
```

### For Share Certificates

Use this prompt to generate share certificate JSON:

```
Generate a JSON share certificate with these details:
- Certificate number: [number]
- Issue date: [date]
- Company: [name, registration number, registered address]
- Shareholder: [full name, address]
- Shares: [quantity, class, nominal value per share, currency]
- Signatories: [list each with role, name, date, optional address]

The quantity_words field will be auto-generated (e.g., 5 becomes "FIVE").
Use UK address format with line1, city, postcode, country.

Output valid JSON matching the share certificate schema exactly - no markdown, no comments.
```

---

## Validation Checklist

### For Invoices
- [ ] `document_type` is `"invoice"` or `"quote"`
- [ ] All required string fields are present (can be empty `""`)
- [ ] Each item has `description`, `quantity`, `unit_price`, `total`
- [ ] Item `total` = `quantity` × `unit_price`
- [ ] `subtotal` = sum of all item totals
- [ ] `tax_amount` = `subtotal` × `tax_rate`
- [ ] `total` = `subtotal` + `tax_amount`
- [ ] Colors are hex format: `"#RRGGBB"`
- [ ] No trailing commas in arrays/objects
- [ ] Numbers are not quoted (no `"100"`, use `100`)

### For Contracts
- [ ] `document_type` is `"document"`
- [ ] `title` is provided
- [ ] `parties` array has at least one party
- [ ] `sections` array has at least one section
- [ ] Each section has `heading` and `content`
- [ ] `signatures` array matches the number of signing parties
- [ ] `variables` object includes all `{{placeholder}}` values used
- [ ] Colors are hex format: `"#RRGGBB"`
- [ ] No trailing commas in arrays/objects

### For Share Certificates
- [ ] `certificate.number` and `certificate.issue_date` are provided
- [ ] `company.name` and `company.registration_number` are provided
- [ ] `company.registered_address` has `line1` and `postcode`
- [ ] `holder.name` and `holder.address` are provided
- [ ] `shares.quantity` is a positive integer
- [ ] `shares.nominal_value` is a positive number
- [ ] `shares.currency` is `"GBP"`, `"EUR"`, or `"USD"` (optional, defaults to GBP)
- [ ] `shares.paid_status` is `"fully paid"`, `"partly paid"`, or `"unpaid"` (optional)
- [ ] `signatories` array has at least one signatory
- [ ] Each signatory has `role`, `name`, and `date`
- [ ] Colors are hex format: `"#RRGGBB"`
- [ ] No trailing commas in arrays/objects
