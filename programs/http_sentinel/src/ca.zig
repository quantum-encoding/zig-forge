// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Trust anchors from memory: PEM (RFC 7468) `CERTIFICATE` blocks parsed into
//! a `std.crypto.Certificate.Bundle` with no filesystem access, for targets
//! that have no system trust store or must not read it.

const std = @import("std");
const Bundle = std.crypto.Certificate.Bundle;

const begin_marker = "-----BEGIN CERTIFICATE-----";
const end_marker = "-----END CERTIFICATE-----";
const base64 = std.base64.standard.decoderWithIgnore(" \t\r\n");

pub const Error = error{
    NoCertificates,
    MissingEndCertificateMarker,
    CertificateAuthorityBundleTooBig,
} || std.base64.Error || Bundle.ParseCertError;

/// Parse every `CERTIFICATE` block in `pem`. Text outside the blocks is
/// ignored, as in a system bundle file. Certificates expired at `now_sec` are
/// skipped and duplicates by subject are kept once, as `Bundle` does when it
/// loads the system store. Fails if no block is present.
pub fn bundleFromPem(gpa: std.mem.Allocator, pem: []const u8, now_sec: i64) Error!Bundle {
    var bundle: Bundle = .empty;
    errdefer bundle.deinit(gpa);

    var blocks: usize = 0;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, pem, start, begin_marker)) |begin| {
        const body_start = begin + begin_marker.len;
        const body_end = std.mem.indexOfPos(u8, pem, body_start, end_marker) orelse
            return error.MissingEndCertificateMarker;
        start = body_end + end_marker.len;
        blocks += 1;

        const encoded = std.mem.trim(u8, pem[body_start..body_end], " \t\r\n");
        const upper = base64.calcSizeUpperBound(encoded.len);
        const decoded_start = std.math.cast(u32, bundle.bytes.items.len) orelse
            return error.CertificateAuthorityBundleTooBig;
        _ = std.math.cast(u32, bundle.bytes.items.len + upper) orelse
            return error.CertificateAuthorityBundleTooBig;
        try bundle.bytes.ensureUnusedCapacity(gpa, upper);
        const dest = bundle.bytes.allocatedSlice()[decoded_start..][0..upper];
        bundle.bytes.items.len += try base64.decode(dest, encoded);
        try bundle.parseCert(gpa, decoded_start, now_sec);
    }
    if (blocks == 0) return error.NoCertificates;
    return bundle;
}
