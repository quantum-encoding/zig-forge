/**
 * @file zigpdf.h
 * @brief Zig PDF Generator - C Foreign Function Interface
 * @version 1.0.0
 *
 * High-performance PDF generation library with support for:
 * - Professional invoices and quotes
 * - Cryptocurrency transaction receipts
 * - QR code generation (BIP21, EIP681, Solana Pay)
 * - Ethereum blockie-style identicons
 *
 * Memory Management:
 * - Input strings are borrowed (caller owns)
 * - Output buffers are allocated by the library
 * - Caller MUST free outputs with zigpdf_free()
 *
 * Thread Safety:
 * - Generation functions (zigpdf_generate_*, zigpdf_qr_*, zigpdf_identicon_*)
 *   are reentrant: they take borrowed inputs and return freshly-allocated
 *   outputs, so distinct threads may call them concurrently.
 * - Error messages use thread-local storage: zigpdf_get_error() returns this
 *   thread's most recent error, valid until the next zigpdf call on the SAME
 *   thread. A generate/get-error pair must stay on one thread.
 * - The extractor result accessors are NOT thread-safe. zigpdf_extract_mdx()
 *   and the zigpdf_extract_meta_json()/zigpdf_extract_image_* /
 *   zigpdf_extract_free_images() family share a single process-global result
 *   (last_meta / last_images); concurrent extraction from multiple threads
 *   races and can double-free. Serialise all extractor calls with a caller-
 *   side lock, or confine extraction to one thread.
 *
 * Example:
 * @code
 * const char* json = "{\"company_name\":\"Acme Corp\", ...}";
 * size_t pdf_len = 0;
 * uint8_t* pdf = zigpdf_generate_invoice(json, &pdf_len);
 * if (pdf) {
 *     fwrite(pdf, 1, pdf_len, fopen("invoice.pdf", "wb"));
 *     zigpdf_free(pdf, pdf_len);
 * } else {
 *     fprintf(stderr, "Error: %s\n", zigpdf_get_error());
 * }
 * @endcode
 */

#ifndef ZIGPDF_H
#define ZIGPDF_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * Error Codes
 * ============================================================================ */

/**
 * @brief Error codes returned by zigpdf functions
 */
typedef enum {
    ZIGPDF_SUCCESS        =  0,  /**< Operation completed successfully */
    ZIGPDF_INVALID_JSON   = -1,  /**< JSON parsing failed */
    ZIGPDF_RENDER_FAILED  = -2,  /**< PDF rendering failed */
    ZIGPDF_OUT_OF_MEMORY  = -3,  /**< Memory allocation failed */
    ZIGPDF_INVALID_ARG    = -4,  /**< Invalid argument provided */
} ZigPdfError;

/* ============================================================================
 * Core Functions
 * ============================================================================ */

/**
 * @brief Generate an invoice PDF from JSON input
 *
 * Parses the JSON and generates a professional invoice PDF document.
 *
 * @param json_input Null-terminated JSON string containing invoice data
 * @param output_len Pointer to receive the length of the output PDF
 * @return Pointer to PDF bytes on success, NULL on error
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 * @note On error, call zigpdf_get_error() for details
 *
 * JSON Schema:
 * @code{.json}
 * {
 *   "document_type": "invoice",
 *   "company_name": "Acme Corp",
 *   "company_address": "123 Business St",
 *   "company_vat": "ESB12345678",
 *   "company_logo_base64": "data:image/png;base64,...",
 *   "client_name": "Client LLC",
 *   "client_address": "456 Client Ave",
 *   "invoice_number": "INV-2025-001",
 *   "invoice_date": "2025-11-29",
 *   "due_date": "2025-12-29",
 *   "items": [
 *     {"description": "Service", "quantity": 10, "unit_price": 100, "total": 1000}
 *   ],
 *   "subtotal": 1000,
 *   "tax_rate": 0.21,
 *   "tax_amount": 210,
 *   "total": 1210,
 *   "notes": "Thank you!",
 *   "payment_terms": "Net 30",
 *   "qr_mode": "crypto",
 *   "crypto_wallet": "0x742d35Cc6634C0532925a3b844Bc9e7595f7ABCD",
 *   "crypto_network": "ethereum",
 *   "crypto_amount": 2.5,
 *   "show_crypto_identicons": true,
 *   "primary_color": "#627eea"
 * }
 * @endcode
 */
uint8_t* zigpdf_generate_invoice(const char* json_input, size_t* output_len);

/**
 * @brief Generate a simple PDF document
 *
 * Creates a basic PDF with a title and body text. Useful for testing.
 *
 * @param title Document title (null-terminated)
 * @param body Document body text (null-terminated)
 * @param output_len Pointer to receive output length
 * @return Pointer to PDF bytes on success, NULL on error
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_generate_simple(const char* title, const char* body, size_t* output_len);

/**
 * @brief Render Markdown text as a PDF document
 *
 * @param md_input Null-terminated Markdown string
 * @param output_len Pointer to receive output length
 * @return Pointer to PDF bytes on success, NULL on error
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_generate_markdown(const char* md_input, size_t* output_len);

/**
 * @brief Free memory allocated by zigpdf functions
 *
 * Must be called for every non-NULL return from zigpdf_generate_* functions.
 *
 * @param ptr Pointer returned by a zigpdf function (may be NULL)
 * @param len Length of the allocated buffer
 */
void zigpdf_free(uint8_t* ptr, size_t len);

/**
 * @brief Get the last error message
 *
 * Returns a description of the most recent error. The returned string is
 * valid until the next zigpdf function call on the same thread.
 *
 * @return Null-terminated error string
 */
const char* zigpdf_get_error(void);

/**
 * @brief What the last PDF made on this thread was made without
 *
 * An image that cannot be read (a damaged logo, say) does not stop a document:
 * the PDF is made without it. This names what was left out, one warning per
 * line. Empty when nothing was, and after a call that failed. Valid until the
 * next zigpdf function call on the same thread.
 *
 * To get no PDF instead, put "logo_required": true in the document's JSON.
 *
 * @return Null-terminated text, never NULL
 */
const char* zigpdf_get_warnings(void);

/**
 * @brief Refuse local files named in a document's JSON, for this process.
 *
 * Several fields take an image as base64, a data: URL or a file path. A server
 * that renders JSON it was sent should call this once at start: from then on no
 * such field, however deeply nested, opens a file or reveals whether one
 * exists. A document naming a file fails, and zigpdf_get_error() says so.
 * Base64 and data: URLs still work. It cannot be undone. The *_to_file
 * functions, whose path comes from the caller, are unaffected.
 */
void zigpdf_refuse_local_files(void);

/**
 * @brief Get library version string
 *
 * @return Null-terminated version string (e.g., "1.0.0")
 */
const char* zigpdf_version(void);

/* ============================================================================
 * PDF -> MDX Extraction (the inverse of generation)
 * ============================================================================
 *
 * The same library both generates PDFs (above) and extracts existing PDFs into
 * MDX (Markdown + YAML frontmatter). The extractor handles classic + xref-stream
 * cross references, object streams, Flate/LZW/ASCIIHex/ASCII85/RunLength filters,
 * simple + Type0/CID fonts (incl. embedded CMaps), multi-column reading order,
 * lists, GFM tables, links, page rotation, empty-user-password encryption
 * (RC4 / AES-128 / AES-256), and image extraction.
 *
 * Memory model:
 * - The returned MDX buffer is caller-owned: free it with zigpdf_free().
 * - Metadata and image blobs are retained in library-owned globals tied to the
 *   MOST RECENT extract call. They are replaced on the next extract call and
 *   released by zigpdf_extract_free_images(). These globals are NOT thread-safe.
 */

/**
 * @brief Extract MDX from PDF bytes with default options.
 *
 * Default options: no image extraction, table + heading detection enabled.
 *
 * @param pdf      Pointer to the input PDF bytes (borrowed; caller retains)
 * @param pdf_len  Length of the input PDF
 * @param out_len  Receives the length of the returned MDX
 * @return Pointer to MDX bytes on success, NULL on error (see zigpdf_get_error)
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_extract_mdx(const uint8_t* pdf, size_t pdf_len, size_t* out_len);

/**
 * @brief Extract MDX from PDF bytes with explicit options.
 *
 * @param pdf             Pointer to the input PDF bytes (borrowed)
 * @param pdf_len         Length of the input PDF
 * @param extract_images  Nonzero: decode image XObjects into blobs reachable via
 *                        zigpdf_extract_image_count/_name/_data (JPEG/JP2 pass
 *                        through; raw/Flate samples are PNG-wrapped). Zero: emit
 *                        a `![image](#)` placeholder only.
 * @param detect_tables   Nonzero: reconstruct aligned cell grids as GFM tables.
 * @param detect_headings Nonzero: promote larger-than-body lines to `#` headings.
 * @param source_name     Optional NUL-terminated name for the frontmatter
 *                        `source:` field (may be NULL).
 * @param out_len         Receives the length of the returned MDX
 * @return Pointer to MDX bytes on success, NULL on error
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_extract_mdx_opts(const uint8_t* pdf, size_t pdf_len,
                                 int extract_images, int detect_tables,
                                 int detect_headings, const char* source_name,
                                 size_t* out_len);

/**
 * @brief Serialize the last extraction's metadata as a JSON object.
 *
 * Fields: pages, has_text_layer, needs_ocr, images_found, tables_found,
 * extraction_method, encrypted. Returns NULL if no extraction has run.
 *
 * @param out_len Receives the length of the returned JSON
 * @return Pointer to JSON bytes, or NULL
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_extract_meta_json(size_t* out_len);

/**
 * @brief Read the values in a PDF's fillable form (AcroForm) as JSON.
 *
 * Returns one JSON object keyed by each field's fully qualified name: a text
 * field's typed text (string), a checkbox's state (true/false), a radio
 * group's chosen state (string) or a multi-select's choices (array). A text
 * field with no value is left out. Reads incremental updates, xref and object
 * streams, and empty-user-password encryption; a document needing a real
 * password fails with "EncryptedUnsupported".
 *
 * Keeps no result state between calls, unlike the extract family; only the
 * error message (zigpdf_get_error) is shared.
 *
 * @param pdf      Pointer to the input PDF bytes (borrowed)
 * @param pdf_len  Length of the input PDF
 * @param out_len  Receives the length of the returned JSON
 * @return Pointer to UTF-8 JSON bytes, or NULL on error (see zigpdf_get_error)
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_read_form_fields(const uint8_t* pdf, size_t pdf_len, size_t* out_len);

/**
 * @brief Number of image blobs captured by the last extract_images run.
 *
 * Indices 0..count-1 are valid for the accessors below. Note this is the count
 * of blobs actually emitted (JPEG/JP2/PNG); it may be lower than the metadata
 * `images_found` (which counts every image XObject, including ones whose color
 * space is not yet wrappable, e.g. Indexed/CMYK).
 *
 * @return Image blob count (0 if the last extract did not request images)
 */
size_t zigpdf_extract_image_count(void);

/**
 * @brief Borrowed pointer to image `idx`'s file name (e.g. "img0.png").
 *
 * The pointer is owned by the library and stays valid until the next extract
 * call or zigpdf_extract_free_images(); it is NOT NUL-terminated and must NOT
 * be freed. Returns NULL (out_len = 0) if idx is out of range.
 *
 * @param idx     Image index in [0, zigpdf_extract_image_count())
 * @param out_len Receives the name length
 * @return Borrowed name pointer, or NULL
 */
const uint8_t* zigpdf_extract_image_name(size_t idx, size_t* out_len);

/**
 * @brief Borrowed pointer to image `idx`'s encoded bytes (a complete JPEG / JP2
 *        / PNG file).
 *
 * Same borrow contract as zigpdf_extract_image_name: do not free; valid until
 * the next extract call or zigpdf_extract_free_images().
 *
 * @param idx     Image index in [0, zigpdf_extract_image_count())
 * @param out_len Receives the byte length
 * @return Borrowed data pointer, or NULL if idx is out of range
 */
const uint8_t* zigpdf_extract_image_data(size_t idx, size_t* out_len);

/**
 * @brief Release the image set retained from the last extract call.
 *
 * Optional — the next extract call frees it automatically — but lets a caller
 * drop the bytes once copied. Idempotent. Invalidates pointers previously
 * returned by zigpdf_extract_image_name / zigpdf_extract_image_data.
 */
void zigpdf_extract_free_images(void);

/* ============================================================================
 * File Output Functions
 * ============================================================================ */

/**
 * @brief Generate invoice and write directly to file
 *
 * Convenience function that generates a PDF and writes it to the specified path.
 *
 * @param json_input Null-terminated JSON string
 * @param output_path Null-terminated file path (absolute path recommended)
 * @return ZIGPDF_SUCCESS on success, error code on failure
 */
ZigPdfError zigpdf_generate_invoice_to_file(const char* json_input, const char* output_path);

/**
 * @brief Generate crypto receipt and write directly to file
 *
 * @param json_input Null-terminated JSON string
 * @param output_path Null-terminated file path
 * @return ZIGPDF_SUCCESS on success, error code on failure
 */
ZigPdfError zigpdf_generate_crypto_receipt_to_file(const char* json_input, const char* output_path);

/* ============================================================================
 * JNI/Android Functions
 * ============================================================================ */

/**
 * @brief JNI-friendly invoice generation
 *
 * Returns a buffer with a 4-byte big-endian length prefix for easy
 * parsing in Java/Kotlin.
 *
 * Buffer format: [4 bytes length (big endian)][PDF data]
 *
 * @param json_input Null-terminated JSON string
 * @param total_len Pointer to receive total buffer length (including header)
 * @return Pointer to buffer on success, NULL on error
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_generate_invoice_jni(const char* json_input, size_t* total_len);

/* ============================================================================
 * Crypto Receipt Functions
 * ============================================================================ */

/**
 * @brief Generate a cryptocurrency transaction receipt PDF
 *
 * Creates a professional receipt document for cryptocurrency transactions
 * with QR codes and optional identicons.
 *
 * @param json_input Null-terminated JSON string containing receipt data
 * @param output_len Pointer to receive the length of the output PDF
 * @return Pointer to PDF bytes on success, NULL on error
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 *
 * Supported Networks:
 * - bitcoin, ethereum, polygon, litecoin, solana, tron
 * - dogecoin, cardano, xrp, bnb, usdt, usdc
 * - bitcoin_cash, lightning
 *
 * JSON Schema:
 * @code{.json}
 * {
 *   "tx_hash": "abc123...",
 *   "from_address": "0x1234...",
 *   "to_address": "0x5678...",
 *   "amount": "1.23456789",
 *   "symbol": "ETH",
 *   "network": "ethereum",
 *   "timestamp": "2025-01-04T12:34:56Z",
 *   "confirmations": 12,
 *   "block_height": 19000000,
 *   "network_fee": "0.002",
 *   "fiat_value": 3500.00,
 *   "fiat_symbol": "USD",
 *   "memo": "Payment for services",
 *   "document_type": "transaction_receipt",
 *   "show_identicons": true,
 *   "primary_color": "#627eea"
 * }
 * @endcode
 */
uint8_t* zigpdf_generate_crypto_receipt(const char* json_input, size_t* output_len);

/* ============================================================================
 * QR Code Functions
 * ============================================================================ */

/**
 * @brief Generate a QR code image
 *
 * Encodes data as a QR code and returns raw RGB pixel data.
 *
 * @param data Null-terminated string to encode
 * @param module_size Size of each QR module in pixels (1-16, recommended 4)
 * @param output_len Pointer to receive output length
 * @return Pointer to image data on success, NULL on error
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 *
 * Output Format:
 * - Bytes 0-3: Width as uint32_t little-endian
 * - Bytes 4-7: Height as uint32_t little-endian
 * - Bytes 8+: RGB pixel data (3 bytes per pixel, row-major)
 *
 * Example:
 * @code
 * size_t len;
 * uint8_t* img = zigpdf_generate_qrcode("bitcoin:bc1q...", 4, &len);
 * if (img) {
 *     uint32_t width = *(uint32_t*)img;
 *     uint32_t height = *(uint32_t*)(img + 4);
 *     uint8_t* pixels = img + 8;
 *     // Use RGB pixels...
 *     zigpdf_free(img, len);
 * }
 * @endcode
 */
uint8_t* zigpdf_generate_qrcode(const char* data, int module_size, size_t* output_len);

/**
 * @brief Generate a QR code as SVG string
 *
 * Produces a compact SVG string with path-based rendering.
 * Supports versions 1-40, auto-detects optimal encoding mode.
 *
 * @param data Null-terminated data string to encode
 * @param output_len Pointer to receive SVG string length
 * @return Pointer to SVG string on success, NULL on error.
 *         Caller must free with zigpdf_free(ptr, *output_len).
 */
uint8_t* zigpdf_generate_qrcode_svg(const char* data, size_t* output_len);

/* ============================================================================
 * Identicon Functions
 * ============================================================================ */

/**
 * @brief Generate an Ethereum blockie-style identicon
 *
 * Creates a deterministic visual identifier from an address string.
 * The same address always produces the same identicon.
 *
 * @param address Null-terminated address string (e.g., "0x1234...")
 * @param scale Scale factor (1-16, recommended 8 for 64x64 output)
 * @param output_len Pointer to receive output length
 * @return Pointer to image data on success, NULL on error
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 *
 * Output Format:
 * - Bytes 0-3: Width as uint32_t little-endian
 * - Bytes 4-7: Height as uint32_t little-endian
 * - Bytes 8+: RGB pixel data (3 bytes per pixel, row-major)
 *
 * The base grid is 8x8, so output dimensions are 8*scale x 8*scale.
 * With scale=8, output is 64x64 pixels.
 */
uint8_t* zigpdf_generate_identicon(const char* address, int scale, size_t* output_len);

/* ============================================================================
 * Supported Crypto Networks
 * ============================================================================ */

/**
 * @brief Supported cryptocurrency networks for invoices and receipts
 *
 * Use these string values for the "crypto_network" and "network" JSON fields:
 *
 * | Network      | Value          | URI Scheme      | Symbol |
 * |--------------|----------------|-----------------|--------|
 * | Bitcoin      | "bitcoin"      | bitcoin:        | BTC    |
 * | Ethereum     | "ethereum"     | ethereum:       | ETH    |
 * | Polygon      | "polygon"      | ethereum:@137   | MATIC  |
 * | Litecoin     | "litecoin"     | litecoin:       | LTC    |
 * | Solana       | "solana"       | solana:         | SOL    |
 * | Tron         | "tron"         | tron:           | TRX    |
 * | Dogecoin     | "dogecoin"     | dogecoin:       | DOGE   |
 * | Cardano      | "cardano"      | web+cardano:    | ADA    |
 * | XRP          | "xrp"          | xrpl:           | XRP    |
 * | BNB          | "bnb"          | ethereum:@56    | BNB    |
 * | USDT         | "usdt"         | ethereum:?token | USDT   |
 * | USDC         | "usdc"         | ethereum:?token | USDC   |
 * | Bitcoin Cash | "bitcoin_cash" | bitcoincash:    | BCH    |
 * | Lightning    | "lightning"    | lightning:      | BTC    |
 */

/* ============================================================================
 * Corporate Document Functions
 * ============================================================================
 *
 * All corporate document functions follow the same pattern:
 *   Buffer output: zigpdf_generate_<type>(json, &len) → PDF bytes or NULL
 *   File output:   zigpdf_generate_<type>_to_file(json, path) → error code
 *
 * Free buffer results with zigpdf_free(). On error, call zigpdf_get_error().
 */

/** @brief Generate a legal contract PDF */
uint8_t* zigpdf_generate_contract(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_contract_to_file(const char* json_input, const char* output_path);

/** @brief Generate a share certificate PDF */
uint8_t* zigpdf_generate_share_certificate(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_share_certificate_to_file(const char* json_input, const char* output_path);

/** @brief Generate a dividend voucher PDF */
uint8_t* zigpdf_generate_dividend_voucher(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_dividend_voucher_to_file(const char* json_input, const char* output_path);

/** @brief Generate a stock transfer document PDF */
uint8_t* zigpdf_generate_stock_transfer(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_stock_transfer_to_file(const char* json_input, const char* output_path);

/** @brief Generate a board resolution PDF */
uint8_t* zigpdf_generate_board_resolution(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_board_resolution_to_file(const char* json_input, const char* output_path);

/** @brief Generate a director consent form PDF */
uint8_t* zigpdf_generate_director_consent(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_director_consent_to_file(const char* json_input, const char* output_path);

/** @brief Generate a director appointment letter PDF */
uint8_t* zigpdf_generate_director_appointment(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_director_appointment_to_file(const char* json_input, const char* output_path);

/** @brief Generate a director resignation letter PDF */
uint8_t* zigpdf_generate_director_resignation(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_director_resignation_to_file(const char* json_input, const char* output_path);

/** @brief Generate a written resolution PDF */
uint8_t* zigpdf_generate_written_resolution(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_written_resolution_to_file(const char* json_input, const char* output_path);

/** @brief Generate a business proposal PDF */
uint8_t* zigpdf_generate_proposal(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_proposal_to_file(const char* json_input, const char* output_path);

/** @brief Generate a template card PDF */
uint8_t* zigpdf_generate_template_card(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_template_card_to_file(const char* json_input, const char* output_path);

/** @brief Generate a clean (minimal) quote PDF */
uint8_t* zigpdf_generate_clean_quote(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_clean_quote_to_file(const char* json_input, const char* output_path);

/** @brief Generate a letter-style quote PDF (Word-document layout) */
uint8_t* zigpdf_generate_letter_quote(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_letter_quote_to_file(const char* json_input, const char* output_path);

/** @brief Render markdown to a PDF file (buffer variant declared above) */
ZigPdfError zigpdf_generate_markdown_to_file(const char* md_input, const char* output_path);

/** @brief Generate a slide-deck presentation PDF */
uint8_t* zigpdf_generate_presentation(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_presentation_to_file(const char* json_input, const char* output_path);

/* ============================================================================
 * Letters
 * ============================================================================ */

/**
 * @brief Generate a letter PDF (Markdown body + letterhead + signature)
 *
 * JSON: {body_markdown, company_name, company_address, sender_contact, date,
 * reference, recipient_name, recipient_address, subject, closing,
 * signature_name, signature_title, signature_image?, background_image?,
 * accent_hex?, margin?, justify?, password?}. See JSON_GUIDE.md.
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_generate_letter(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_letter_to_file(const char* json_input, const char* output_path);

/**
 * @brief Generate a letter whose body comes from a zig_legend template
 *
 * JSON: {legend_toml, template, scenario?, bindings?, letter?}. The template
 * renders to the Markdown body; text fields of `letter` (the
 * zigpdf_generate_letter fields) may hold {PLACEHOLDERS} too. Bindings are
 * type-checked against the legend.
 *
 * Returns NULL, with the reason in zigpdf_get_error() ("Legend letter: ..."),
 * when the legend or template does not parse, the template uses a name the
 * legend does not declare, the scenario is unknown, a required variable is
 * unbound or blank, or a value fails its type (enum, int bounds, money,
 * date, bool). A letter with an unfilled placeholder is never produced.
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_generate_legend_letter(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_legend_letter_to_file(const char* json_input, const char* output_path);

/**
 * @brief Generate a one-page personalised solar letter
 *
 * Input: {installer, letter, package, stats, image, offer}; see
 * src/solar_letter.zig and templates/solar-letter/ for the schema and samples.
 * The offer is a price, finance or grant block; a finance offer must carry
 * every part of its representative example. Returns NULL (and
 * zigpdf_get_error() names the field, prefixed "Solar letter: ") on a
 * missing, unknown or unprintable field, an unreadable image, or text that
 * doesn't fit its space on the page.
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_generate_solar_letter(const char* json_input, size_t* output_len);
ZigPdfError zigpdf_generate_solar_letter_to_file(const char* json_input, const char* output_path);

/**
 * @brief Render a legend letter's text only (no PDF)
 *
 * Same input as zigpdf_generate_legend_letter. Returns UTF-8 JSON (not
 * NUL-terminated; use output_len):
 * {"body_markdown": "...", "letter": {"company_name": "...", "subject": "...", ...}}
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_legend_render_text(const char* json_input, size_t* output_len);

/**
 * @brief Describe a legend so an app can build an input form
 *
 * JSON in: {legend_toml, template?}. Returns UTF-8 JSON (not NUL-terminated):
 * {"name", "variables": [{name, type, required, description, default,
 * values, currency?, decimals?, min?, max?, sep?, by?, map?,
 * used_by_template?}], "scenarios": [{name, set}],
 * "template"?: {variables, undeclared}}
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_legend_describe(const char* json_input, size_t* output_len);

/* ============================================================================
 * Word documents
 *
 * This library also exports zig_docx's C API (zig_docx_md_to_docx,
 * zig_docx_to_markdown, zig_docx_xlsx_to_csv, zig_docx_info, ...). Those are
 * declared in zig_docx.h (programs/zig_docx/include/zig_docx.h), which is
 * not included here; include it alongside this header to call them. Free
 * their results with the zig_docx_free* functions, not zigpdf_free.
 * ============================================================================ */

/**
 * @brief Lay out a Word document's body as a letter PDF
 *
 * @param docx_bytes  The .docx file contents
 * @param letter_json Letter frame (zigpdf_generate_letter's fields without
 *                    body_markdown), or NULL for none
 * @return PDF bytes, or NULL with "DOCX: <reason>" in zigpdf_get_error()
 *         (e.g. the input is not a Word document)
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_docx_to_letter(const uint8_t* docx_bytes, size_t docx_len, const char* letter_json, size_t* output_len);

/**
 * @brief Turn a Word letter with {PLACEHOLDERS} into a zig_legend template
 *
 * Returns UTF-8 JSON (not NUL-terminated):
 * {"template": "...", "placeholders": ["CLIENT_NAME", ...],
 *  "legend_toml": "<draft legend>", "images": [{"name", "data"}]}
 * Placeholders split across Word runs, half-formatted, or with autocorrected
 * quotes are repaired.
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_docx_to_legend_template(const uint8_t* docx_bytes, size_t docx_len, size_t* output_len);

/**
 * @brief Render a legend letter as an editable Word .docx
 *
 * Same input as zigpdf_generate_legend_letter; letter.letterhead_image
 * (PNG/JPEG, base64 or data: URL) becomes the Word letterhead.
 *
 * @note Caller must free the returned buffer with zigpdf_free()
 */
uint8_t* zigpdf_legend_letter_to_docx(const char* json_input, size_t* output_len);

/* ============================================================================
 * QR Code Modes for Invoices
 * ============================================================================ */

/**
 * @brief Supported QR code modes for invoices
 *
 * Use these string values for the "qr_mode" JSON field:
 *
 * | Mode         | Value          | Description                      |
 * |--------------|----------------|----------------------------------|
 * | None         | "none"         | No QR code displayed             |
 * | VeriFactu    | "verifactu"    | Spanish e-invoicing compliance   |
 * | Payment Link | "payment_link" | Stripe/PayPal payment URL        |
 * | Bank Details | "bank_details" | UK Faster Payments format        |
 * | Verification | "verification" | Invoice verification URL         |
 * | Crypto       | "crypto"       | Cryptocurrency payment address   |
 */

#ifdef __cplusplus
}
#endif

#endif /* ZIGPDF_H */
