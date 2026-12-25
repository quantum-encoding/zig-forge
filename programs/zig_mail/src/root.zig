//! zig_mail: Internet mail. See README.md for what is supported and what is not.
//!
//! - `Message`: a message read into its parts.
//! - `compose`: a message written.
//! - `address`, `date`, `param`, `header`, `encoded_word`, `codec`, `charset`: the pieces.
//! - `smtp`: a message sent, over the caller's `Transport`; `sasl`, `mta_sts`.
//! - `smtp_server`: messages received.
//! - `imap`: a mailbox read and changed; `imap_data`: what the server says about messages.
//! - `dkim`, `spf`, `dmarc`, `arc`, `authres`: who a message is from, with the caller's `dns.Resolver`.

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

pub const dkim = @import("dkim.zig");
pub const spf = @import("spf.zig");
pub const dmarc = @import("dmarc.zig");
pub const arc = @import("arc.zig");
pub const authres = @import("authres.zig");
pub const dns = @import("dns.zig");
pub const rsa = @import("rsa.zig");
pub const tags = @import("tags.zig");
pub const zone = @import("zone.zig");

pub const line = @import("line.zig");
pub const Transport = line.Transport;
pub const sasl = @import("sasl.zig");
pub const smtp = @import("smtp.zig");
pub const smtp_server = @import("smtp_server.zig");
pub const imap = @import("imap.zig");
pub const imap_data = @import("imap_data.zig");
pub const mta_sts = @import("mta_sts.zig");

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
    _ = dkim;
    _ = spf;
    _ = dmarc;
    _ = arc;
    _ = authres;
    _ = dns;
    _ = rsa;
    _ = tags;
    _ = zone;
    _ = line;
    _ = sasl;
    _ = smtp;
    _ = smtp_server;
    _ = imap;
    _ = imap_data;
    _ = mta_sts;
}
