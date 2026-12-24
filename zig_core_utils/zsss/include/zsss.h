/**
 * zsss - Shamir Secret Sharing Library
 *
 * C-compatible FFI interface for:
 *   - Shamir Secret Sharing (split secrets into shares, combine to recover)
 *   - Steganography (hide data in PNG images with optional encryption)
 *   - Event Tickets (multi-layer steganographic ticketing system)
 *
 * Build: zig build (produces libzsss.a and libzsss.so)
 *
 * Usage:
 *   1. zsss_init() does nothing and is optional; it is kept for existing callers
 *   2. All returned buffers must be freed with zsss_free(), which wipes them first
 *   3. Check error_code in ZsssBuffer for success/failure
 *   4. For tickets, free ZsssTicketInfo with zsss_ticket_info_free()
 *
 * Pointers: a NULL pointer with a non-zero length is refused with
 * ZSSS_ERR_INVALID_INPUT, never dereferenced and never read as "absent". NULL is
 * accepted with length 0, and for the optional inputs documented as such
 * (passphrase, password, seat, tier) it means "none" only with length 0.
 *
 * Frames: a buffer of length-prefixed frames ([len:u32le][bytes]...) passed to
 * zsss_combine or zsss_slip39_combine must consist of whole frames exactly; a
 * length running past the end or trailing bytes shorter than a prefix is
 * ZSSS_ERR_INVALID_INPUT.
 */

#ifndef ZSSS_H
#define ZSSS_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Error codes */
#define ZSSS_OK                          0
#define ZSSS_ERR_INVALID_INPUT          -1
#define ZSSS_ERR_THRESHOLD_TOO_LOW      -2
#define ZSSS_ERR_THRESHOLD_EXCEEDS_SHARES -3
#define ZSSS_ERR_TOO_MANY_SHARES        -4
#define ZSSS_ERR_EMPTY_SECRET           -5
#define ZSSS_ERR_NO_SHARES              -6
#define ZSSS_ERR_INSUFFICIENT_SHARES    -7
#define ZSSS_ERR_CHECKSUM_MISMATCH      -8
#define ZSSS_ERR_SECRET_VERIFICATION_FAILED -9
#define ZSSS_ERR_OUT_OF_MEMORY          -10
#define ZSSS_ERR_IMAGE_TOO_SMALL        -11
#define ZSSS_ERR_INVALID_PNG            -12
#define ZSSS_ERR_INVALID_MAGIC          -13
#define ZSSS_ERR_DECRYPTION_FAILED      -14
#define ZSSS_ERR_INVALID_PASSWORD       -15
#define ZSSS_ERR_TICKET_NOT_FOUND       -16
#define ZSSS_ERR_TICKET_EXPIRED         -17
#define ZSSS_ERR_TICKET_INVALID         -18  /* not signed by this organizer, or changed since */
#define ZSSS_ERR_LAYER_OCCUPIED         -19
/* SLIP-0039 */
#define ZSSS_ERR_SLIP39_INVALID_MNEMONIC   -20
#define ZSSS_ERR_SLIP39_INVALID_SHARE_SET  -21
#define ZSSS_ERR_SLIP39_INVALID_DIGEST     -22
#define ZSSS_ERR_SLIP39_INVALID_CONFIG     -23
#define ZSSS_ERR_SLIP39_INVALID_PASSPHRASE -24
/* Steganography (added 2026-10-11; before, every extract failure was INVALID_MAGIC
 * and every embed failure IMAGE_TOO_SMALL). Existing values are unchanged. */
#define ZSSS_ERR_PNG_UNSUPPORTED        -25  /* not 8-bit, interlaced, or indexed on embed */
#define ZSSS_ERR_PNG_CRC_MISMATCH       -26  /* chunk CRC or zlib Adler-32 wrong */
#define ZSSS_ERR_PNG_TOO_LARGE          -27  /* over 16 Mpx or 65536 px per side */
#define ZSSS_ERR_STEGO_CORRUPTED        -28  /* hidden-data header corrupt / bad version */
#define ZSSS_ERR_RANDOM_FAILURE         -29  /* OS CSPRNG failed (embed with password, split) */
/* Native share format, version 2 (zsss_split / zsss_combine) */
/* A share in an older format this library no longer reads (version 1, as written
 * before the version-2 format); the backup must be re-made. Reported for any
 * version-1 share in the set, before any other share is judged, so an old backup
 * never comes back as ZSSS_ERR_CHECKSUM_MISMATCH or ZSSS_ERR_INVALID_INPUT. */
#define ZSSS_ERR_UNSUPPORTED_FORMAT_VERSION -30
#define ZSSS_ERR_SHARE_SET_MISMATCH         -31  /* shares of different splits, parameters or a repeated index */
#define ZSSS_ERR_UNKNOWN_SHARE_VERSION      -32  /* version byte neither 1 nor 2: corrupt, or from a newer zsss */
#define ZSSS_ERR_TICKET_OTHER_EVENT         -33  /* signed by this organizer, for another event */
#define ZSSS_ERR_UNKNOWN                -99

/**
 * Result buffer returned by zsss functions.
 * Must be freed with zsss_free() when done.
 */
typedef struct {
    uint8_t* data;      /* Pointer to data (NULL on error) */
    size_t len;         /* Length of data in bytes */
    int32_t error_code; /* ZSSS_OK on success, error code otherwise */
} ZsssBuffer;

/**
 * Does nothing: the library keeps no global state. Kept for the ABI; safe to call
 * any number of times from any thread.
 */
void zsss_init(void);

/**
 * Get library version string.
 * @return Null-terminated version string (do not free)
 */
const char* zsss_version(void);

/**
 * Free a buffer returned by zsss functions.
 * @param buf The buffer to free
 */
void zsss_free(ZsssBuffer buf);

/**
 * Get human-readable error message for an error code.
 * @param error_code Error code from ZsssBuffer.error_code
 * @return Null-terminated error message (do not free)
 */
const char* zsss_error_message(int32_t error_code);

/*
 * ============================================================================
 * Shamir Secret Sharing
 * ============================================================================
 *
 * zsss's own share format, version 2 (not interoperable; for that use SLIP-0039
 * below). Each share is
 *
 *   version(1) = 2 | threshold(1) | total(1) | index(1) | set_id(16)
 *   | data_len(4, LE) | data(data_len) | crc32(4, LE)
 *
 * set_id is random, one per split. data is the share of the payload
 * HMAC-SHA256(key = R, msg = secret)[0..4] || R(16 random bytes) || secret, so
 * data_len = secret_len + 20 and no share holds any function of the secret.
 * Combining checks the digest in constant time and that every share past the
 * threshold lies on the same polynomial. Only version 2 is read or written:
 * version-1 shares (which stored SHA256(secret)[0..4] in every share) are refused
 * with ZSSS_ERR_UNSUPPORTED_FORMAT_VERSION, and there is no conversion; recover
 * such a secret with the zsss that wrote the shares, then split it again.
 */

/**
 * Split a secret into n shares with threshold k.
 *
 * @param secret_ptr Pointer to secret data
 * @param secret_len Length of secret in bytes
 * @param threshold Minimum shares needed to recover (k, must be >= 2)
 * @param num_shares Total shares to create (n, must be >= threshold, <= 255)
 * @return ZsssBuffer containing concatenated length-prefixed shares
 *         Format: [len1:u32le][share1][len2:u32le][share2]...
 *         Errors: ZSSS_ERR_EMPTY_SECRET, ZSSS_ERR_INVALID_INPUT (threshold or
 *         count), ZSSS_ERR_RANDOM_FAILURE, ZSSS_ERR_OUT_OF_MEMORY
 *
 * Example:
 *   ZsssBuffer result = zsss_split(secret, 32, 3, 5);
 *   if (result.error_code == ZSSS_OK) {
 *       // Use result.data, result.len
 *       zsss_free(result);
 *   }
 */
ZsssBuffer zsss_split(
    const uint8_t* secret_ptr,
    size_t secret_len,
    uint8_t threshold,
    uint8_t num_shares
);

/**
 * Combine shares to recover the original secret.
 *
 * @param shares_ptr Pointer to concatenated length-prefixed shares
 *                   (same format as zsss_split output); k or more of one split
 * @param shares_len Total length of shares data
 * @return ZsssBuffer containing recovered secret
 *         Errors: ZSSS_ERR_NO_SHARES, ZSSS_ERR_INVALID_INPUT (framing),
 *         ZSSS_ERR_UNSUPPORTED_FORMAT_VERSION (a version-1 share anywhere in the
 *         set), ZSSS_ERR_UNKNOWN_SHARE_VERSION, ZSSS_ERR_CHECKSUM_MISMATCH (CRC or
 *         length), ZSSS_ERR_INSUFFICIENT_SHARES (fewer than k),
 *         ZSSS_ERR_SHARE_SET_MISMATCH (not one split),
 *         ZSSS_ERR_SECRET_VERIFICATION_FAILED (digest, or a share past the
 *         threshold off the polynomial), ZSSS_ERR_OUT_OF_MEMORY
 *
 * Example:
 *   ZsssBuffer secret = zsss_combine(shares_data, shares_len);
 *   if (secret.error_code == ZSSS_OK) {
 *       // Use secret.data, secret.len
 *       zsss_free(secret);
 *   }
 */
ZsssBuffer zsss_combine(
    const uint8_t* shares_ptr,
    size_t shares_len
);

/*
 * ============================================================================
 * SLIP-0039 (interoperable mnemonic shares)
 * ============================================================================
 *
 * A different scheme from zsss_split/zsss_combine above: shares produced here
 * are standard SLIP-0039 mnemonics and interoperate with other SLIP-39
 * implementations (Trezor, Electrum, Sparrow, python-shamir-mnemonic).
 * See docs/slip-0039.md for the specification.
 */

/**
 * Split a master secret into SLIP-0039 mnemonic shares.
 *
 * @param secret_ptr         Master secret. Must be >= 16 bytes with an even
 *                           length (>= 128 bits of entropy, a whole number of
 *                           16-bit units). For a BIP-32 wallet this is the
 *                           BIP-32 master seed.
 * @param secret_len         Length of the master secret in bytes
 * @param group_threshold    Number of groups required to recover (1..group_count)
 * @param group_specs_ptr    group_count pairs of bytes, one pair per group:
 *                           (member_threshold, member_count). Both 1..16, and
 *                           member_threshold <= member_count. A group with
 *                           member_threshold 1 must have member_count 1.
 * @param group_count        Number of groups (1..16). For a plain k-of-n backup
 *                           pass group_threshold 1 and a single {k, n} pair.
 * @param passphrase_ptr     Passphrase, or NULL (with length 0) for none. Printable ASCII only
 *                           (code points 32-126).
 * @param passphrase_len     Passphrase length in bytes
 * @param iteration_exponent 0..15; total PBKDF2 iterations are 10000 << e.
 *                           Use 1 to match the reference implementation default.
 * @param extendable         Set the extendable backup flag. Pass true for new
 *                           backups; false only to match a pre-2023 share set.
 * @return ZsssBuffer holding the mnemonics as length-prefixed UTF-8 strings,
 *         [len1:u32le][mnemonic1][len2:u32le][mnemonic2]..., ordered group 0's
 *         members first. Free with zsss_free().
 *
 * Example:
 *   uint8_t groups[2] = {3, 5};  // one group, 3 of 5
 *   ZsssBuffer r = zsss_slip39_generate(seed, 32, 1, groups, 1,
 *                                       "hunter2", 7, 1, true);
 */
ZsssBuffer zsss_slip39_generate(
    const uint8_t* secret_ptr,
    size_t secret_len,
    uint8_t group_threshold,
    const uint8_t* group_specs_ptr,
    size_t group_count,
    const uint8_t* passphrase_ptr,
    size_t passphrase_len,
    uint8_t iteration_exponent,
    bool extendable
);

/**
 * Recover a master secret from SLIP-0039 mnemonics.
 *
 * @param mnemonics_ptr  Length-prefixed UTF-8 mnemonic strings, same framing as
 *                       zsss_slip39_generate output
 * @param mnemonics_len  Total length of the mnemonics buffer
 * @param passphrase_ptr Passphrase, or NULL (with length 0) for none
 * @param passphrase_len Passphrase length in bytes
 * @return ZsssBuffer holding the recovered master secret. Free with zsss_free().
 *
 * Exactly group_threshold groups must be supplied, and exactly each of those
 * groups' member_threshold shares — no more and no fewer, and no share twice:
 * a repeated share is ZSSS_ERR_SLIP39_INVALID_SHARE_SET.
 *
 * SLIP-0039 provides no way to verify the passphrase: a wrong passphrase
 * returns a DIFFERENT master secret with ZSSS_OK, it does not error. This is
 * specified behaviour (plausible deniability), not a defect.
 */
ZsssBuffer zsss_slip39_combine(
    const uint8_t* mnemonics_ptr,
    size_t mnemonics_len,
    const uint8_t* passphrase_ptr,
    size_t passphrase_len
);

/*
 * ============================================================================
 * Steganography
 * ============================================================================
 */

/**
 * Embed data into a PNG image using LSB steganography.
 *
 * @param png_ptr Pointer to PNG image data
 * @param png_len Length of PNG data
 * @param data_ptr Pointer to data to embed
 * @param data_len Length of data to embed
 * @param password_ptr Password for encryption (NULL with length 0 for no encryption)
 * @param password_len Length of password (must be 0 if password_ptr is NULL)
 * @param layer_slot Layer slot for multi-layer embedding (-1 for default, 0-255 for specific layer)
 * @return ZsssBuffer containing new PNG with embedded data
 *
 * With a password the call runs Argon2id once (64 MiB, 3 passes), so it needs that much
 * memory and part of a second; call it off the main thread. The picture is written in
 * format version 2, which libraries from before it do not read.
 *
 * The carrier must be an 8-bit, non-interlaced PNG of colour type 0, 2, 4 or 6 (grey,
 * RGB, grey+alpha, RGBA), at most 16 megapixels. Every chunk CRC and the zlib Adler-32
 * are verified. Error codes: ZSSS_ERR_INVALID_INPUT (empty input), ZSSS_ERR_INVALID_PNG
 * (not a PNG, truncated, corrupt stream), ZSSS_ERR_PNG_UNSUPPORTED (16-bit, interlaced,
 * indexed), ZSSS_ERR_PNG_CRC_MISMATCH, ZSSS_ERR_PNG_TOO_LARGE, ZSSS_ERR_IMAGE_TOO_SMALL
 * (not enough pixels for the data), ZSSS_ERR_RANDOM_FAILURE, ZSSS_ERR_OUT_OF_MEMORY.
 *
 * Example:
 *   // Simple embed without encryption
 *   ZsssBuffer output = zsss_stego_embed(png, png_len, data, data_len, NULL, 0, -1);
 *
 *   // Embed with password encryption
 *   ZsssBuffer output = zsss_stego_embed(png, png_len, data, data_len, "password", 8, -1);
 *
 *   // Multi-layer embed (layer 0 for public, layer 1 for private)
 *   ZsssBuffer output = zsss_stego_embed(png, png_len, cert, cert_len, "public", 6, 0);
 */
ZsssBuffer zsss_stego_embed(
    const uint8_t* png_ptr,
    size_t png_len,
    const uint8_t* data_ptr,
    size_t data_len,
    const uint8_t* password_ptr,
    size_t password_len,
    int16_t layer_slot
);

/**
 * Extract data from a PNG image with embedded steganographic data.
 *
 * @param png_ptr Pointer to PNG image data
 * @param png_len Length of PNG data
 * @param password_ptr Password for decryption (NULL with length 0 if data wasn't encrypted)
 * @param password_len Length of password (must be 0 if password_ptr is NULL)
 * @param layer_slot Layer slot to extract from (-1 for default, 0-255 for specific layer)
 * @return ZsssBuffer containing extracted data
 *
 * With a password the call runs Argon2id once, as embedding does. Pictures of format
 * version 1, from earlier libraries, are read as well.
 *
 * Error codes: ZSSS_ERR_INVALID_INPUT, ZSSS_ERR_INVALID_PNG, ZSSS_ERR_PNG_UNSUPPORTED,
 * ZSSS_ERR_PNG_CRC_MISMATCH, ZSSS_ERR_PNG_TOO_LARGE (the image, as for embed);
 * ZSSS_ERR_IMAGE_TOO_SMALL (fewer pixels than a stego header needs);
 * ZSSS_ERR_INVALID_MAGIC (no hidden data at this layer/password);
 * ZSSS_ERR_STEGO_CORRUPTED (header found but its length or version is impossible);
 * ZSSS_ERR_DECRYPTION_FAILED (payload tampered or wrong key); ZSSS_ERR_OUT_OF_MEMORY.
 *
 * Example:
 *   ZsssBuffer extracted = zsss_stego_extract(png, png_len, "password", 8, -1);
 *   if (extracted.error_code == ZSSS_OK) {
 *       // Use extracted.data, extracted.len
 *       zsss_free(extracted);
 *   }
 */
ZsssBuffer zsss_stego_extract(
    const uint8_t* png_ptr,
    size_t png_len,
    const uint8_t* password_ptr,
    size_t password_len,
    int16_t layer_slot
);

/*
 * ============================================================================
 * Event Tickets
 * ============================================================================
 *
 * Tickets signed by an organizer (Ed25519), each hidden in one of the 256 layers of a
 * picture under its own password.
 *
 * Whoever checks a ticket needs the organizer's public key from somewhere they trust,
 * never from the ticket or its sender. A signature does not stop a ticket from being
 * passed on: the door must also keep a list of the ticket IDs it has let in.
 */

/** Bytes of an organizer's secret key and of a public key. */
#define ZSSS_TICKET_KEY_LEN 32

/** What a ticket says. Free with zsss_ticket_info_free(). Strings are not terminated. */
typedef struct {
    uint8_t* event_id;
    size_t event_id_len;
    uint8_t* ticket_id;     /* 32 hex digits, unique */
    size_t ticket_id_len;
    uint8_t* seat;          /* NULL if none */
    size_t seat_len;
    uint8_t* tier;          /* NULL if none */
    size_t tier_len;
    int64_t issued_at;      /* Unix time */
    int64_t expires_at;     /* Unix time, 0 if none */
    uint8_t layer;          /* 0-255 */
} ZsssTicketInfo;

/**
 * Make an organizer's key pair.
 *
 * @param secret_out Receives ZSSS_TICKET_KEY_LEN bytes. Anyone who has them can issue
 *                   tickets: keep them in the Keychain or Keystore, never in the app that
 *                   checks tickets.
 * @param public_out Receives ZSSS_TICKET_KEY_LEN bytes, for everyone who checks tickets
 * @return ZSSS_OK, ZSSS_ERR_INVALID_INPUT or ZSSS_ERR_RANDOM_FAILURE
 */
int32_t zsss_ticket_keygen(uint8_t* secret_out, uint8_t* public_out);

/** The public key that belongs to a secret key. */
int32_t zsss_ticket_public_key(const uint8_t* secret_ptr, uint8_t* public_out);

/**
 * Sign a ticket, with a new random ID, and hide it in a layer of a PNG image.
 *
 * Whatever that layer held is replaced. For several tickets, pass the result of one call
 * as the image of the next.
 *
 * @param secret_ptr The organizer's secret key, ZSSS_TICKET_KEY_LEN bytes
 * @param event_id_ptr, seat_ptr, tier_ptr UTF-8 without control or writing-direction characters; seat and tier
 *                   may be NULL with length 0
 * @param password_ptr The attendee's password. Use a random one of 16 characters or more
 * @param layer 0-255
 * @param issued_at Unix time
 * @param expires_at Unix time after issued_at, or 0 for none
 * @return The new PNG, or an error code as for zsss_stego_embed
 */
ZsssBuffer zsss_ticket_issue(
    const uint8_t* png_ptr,
    size_t png_len,
    const uint8_t* secret_ptr,
    const uint8_t* event_id_ptr,
    size_t event_id_len,
    const uint8_t* password_ptr,
    size_t password_len,
    uint8_t layer,
    const uint8_t* seat_ptr,
    size_t seat_len,
    const uint8_t* tier_ptr,
    size_t tier_len,
    int64_t issued_at,
    int64_t expires_at
);

/**
 * Find the ticket a password opens, in any layer, and check it. Only ZSSS_OK is a valid
 * ticket.
 *
 * @param organizer_ptr The organizer's public key, ZSSS_TICKET_KEY_LEN bytes
 * @param event_id_ptr The event at this door; NULL with length 0 takes any event of the
 *                     organizer
 * @param now The time, as Unix time
 * @param out_info Filled when the organizer signed the ticket (the first three codes
 *                 below), otherwise empty. Free it in every case
 * @return ZSSS_OK
 *         ZSSS_ERR_TICKET_EXPIRED      signed, but its time is over
 *         ZSSS_ERR_TICKET_OTHER_EVENT  signed, for another event
 *         ZSSS_ERR_TICKET_INVALID      not signed by this organizer, or changed
 *         ZSSS_ERR_TICKET_NOT_FOUND    this password opens no ticket
 *         or an error with the image, as for zsss_stego_extract
 */
int32_t zsss_ticket_verify(
    const uint8_t* png_ptr,
    size_t png_len,
    const uint8_t* password_ptr,
    size_t password_len,
    const uint8_t* organizer_ptr,
    const uint8_t* event_id_ptr,
    size_t event_id_len,
    int64_t now,
    ZsssTicketInfo* out_info
);

/**
 * Read what the ticket a password opens says, for showing it to its holder.
 *
 * NOTHING IS CHECKED: anyone can write a ticket that says anything. Whoever decides on
 * the strength of a ticket must use zsss_ticket_verify.
 *
 * @param out_info Filled on ZSSS_OK, otherwise empty. Free it in every case
 * @return ZSSS_OK, ZSSS_ERR_TICKET_NOT_FOUND, or an error with the image
 */
int32_t zsss_ticket_read(
    const uint8_t* png_ptr,
    size_t png_len,
    const uint8_t* password_ptr,
    size_t password_len,
    ZsssTicketInfo* out_info
);

/** Free a ticket's strings and empty it. NULL does nothing. */
void zsss_ticket_info_free(ZsssTicketInfo* info);

/**
 * How much an image holds.
 *
 * @param bytes_per_ticket Receives the bytes of ticket text a layer holds (may be NULL).
 *                         A ticket takes about 250 bytes and its event, seat and tier
 * @return The number of layers, 256, or 0 for an unreadable image
 */
int32_t zsss_ticket_capacity(
    const uint8_t* png_ptr,
    size_t png_len,
    size_t* bytes_per_ticket
);

#ifdef __cplusplus
}
#endif

#endif /* ZSSS_H */
