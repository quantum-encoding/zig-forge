//! What a PDF was made without.
//!
//! An image that cannot be read does not stop a document: it is drawn without
//! it, and the reader of the PDF sees nothing wrong. The renderers name what
//! they left out here, for the command line and `zigpdf_get_warnings` to pass
//! on. One text per thread, about the last PDF started on that thread.

const std = @import("std");

/// The images a caller can supply.
pub const Slot = enum {
    logo,
    contract_logo,
    qr,
    signature,
    property,
    example,
    watermark,
    background,
    picture,

    fn warning(comptime slot: Slot) []const u8 {
        return switch (slot) {
            .contract_logo => "the company name leaves no room for the company logo; the PDF was made without it",
            else => slot.name() ++ " could not be read; the PDF was made without it",
        };
    }

    fn name(slot: Slot) []const u8 {
        return switch (slot) {
            .logo, .contract_logo => "the company logo",
            .qr => "the QR code image",
            .signature => "a signature image",
            .property => "the property image",
            .example => "the example image",
            .watermark => "the watermark image",
            .background => "the background image",
            .picture => "a picture",
        };
    }
};

/// Room for every slot's line, the breaks between them and the final 0.
const capacity = blk: {
    var n: usize = 1;
    for (std.enums.values(Slot)) |slot| n += slot.warning().len + 1;
    break :blk n;
};

threadlocal var buf: [capacity]u8 = @splat(0);
threadlocal var len: usize = 0;
threadlocal var seen: std.EnumSet(Slot) = .empty;

/// Forget the last document. `PdfDocument.init` calls this.
pub fn clear() void {
    len = 0;
    buf[0] = 0;
    seen = .empty;
}

/// Record an image that was given and is not in the PDF. Each slot is named
/// once, however many images of that kind were left out.
pub fn leftOut(slot: Slot) void {
    if (seen.contains(slot)) return;
    seen.insert(slot);
    if (len > 0) append("\n");
    switch (slot) {
        inline else => |s| append(comptime s.warning()),
    }
    buf[len] = 0;
}

/// Always fits: `capacity` counts every line, and each is written once.
fn append(s: []const u8) void {
    @memcpy(buf[len..][0..s.len], s);
    len += s.len;
}

/// Whether the caller sent an image: empty text is a field left blank.
pub fn given(src: ?[]const u8) bool {
    const s = src orelse return false;
    return s.len > 0;
}

/// For a document about to be drawn without a logo. `sent` is whether the
/// caller gave one, `required` its "logo_required".
pub fn noLogo(sent: bool, required: bool) error{ LogoUnreadable, LogoMissing }!void {
    if (required) return if (sent) error.LogoUnreadable else error.LogoMissing;
    if (sent) leftOut(.logo);
}

/// One warning per line; empty when nothing was left out.
pub fn text() [:0]const u8 {
    return buf[0..len :0];
}

test "every slot fits, each is named once, and clear forgets them" {
    clear();
    defer clear();
    try std.testing.expectEqualStrings("", text());
    for (0..2) |_| for (std.enums.values(Slot)) |slot| leftOut(slot);
    try std.testing.expectEqual(capacity - 2, text().len); // no break after the last line, and the 0
    try std.testing.expectEqual(std.enums.values(Slot).len - 1, std.mem.count(u8, text(), "\n"));
    clear();
    try std.testing.expectEqualStrings("", text());
}
