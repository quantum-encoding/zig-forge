//! zig_mail: Internet mail. See README.md for what is supported and what is not.
//!
//! - `Message`: a message read into its parts.
//! - `compose`: a message written.
//! - `address`, `date`, `param`, `header`, `encoded_word`, `codec`, `charset`: the pieces.

pub const message = @import("message.zig");
pub const Message = message.Message;
pub const Part = message.Part;
pub const Limits = message.Limits;
pub const safeFileName = message.safeFileName;

pub const compose = @import("compose.zig");
pub const Draft = compose.Draft;
pub const Body = compose.Body;
pub const Entropy = compose.Entropy;

pub const address = @import("address.zig");
pub const Mailbox = address.Mailbox;
pub const Address = address.Address;
pub const date = @import("date.zig");
pub const Date = date.Date;
pub const param = @import("param.zig");
pub const header = @import("header.zig");
pub const Field = header.Field;
pub const encoded_word = @import("encoded_word.zig");
pub const codec = @import("codec.zig");
pub const charset = @import("charset.zig");
pub const text = @import("text.zig");

test {
    _ = message;
    _ = compose;
    _ = address;
    _ = date;
    _ = param;
    _ = header;
    _ = encoded_word;
    _ = codec;
    _ = charset;
    _ = text;
}
