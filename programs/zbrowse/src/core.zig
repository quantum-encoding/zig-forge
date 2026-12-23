//! zbrowse's page engine: bytes in, pixels out, no network and no files.
pub const dom = @import("html/dom.zig");
pub const tokenizer = @import("html/tokenizer.zig");
pub const parser = @import("html/parser.zig");
pub const entities = @import("html/entities.zig");
pub const url = @import("url.zig");
pub const charset = @import("charset.zig");
pub const css_tokenizer = @import("css/tokenizer.zig");
pub const values = @import("css/values.zig");
pub const props = @import("css/props.zig");
pub const selector = @import("css/selector.zig");
pub const sheet = @import("css/sheet.zig");
pub const style = @import("css/style.zig");
pub const text = @import("text.zig");
pub const box = @import("layout/box.zig");
pub const flow = @import("layout/flow.zig");
pub const image = @import("image/image.zig");
pub const decode = @import("image/decode.zig");
pub const list = @import("paint/list.zig");
pub const render = @import("paint/render.zig");
pub const page = @import("page.zig");

test {
    _ = dom;
    _ = tokenizer;
    _ = parser;
    _ = entities;
    _ = url;
    _ = charset;
    _ = css_tokenizer;
    _ = values;
    _ = props;
    _ = selector;
    _ = sheet;
    _ = style;
    _ = text;
    _ = box;
    _ = flow;
    _ = image;
    _ = decode;
    _ = @import("image/tests.zig");
    _ = list;
    _ = render;
    _ = page;
    _ = @import("layout/unicode.zig");
    _ = @import("layout/tests.zig");
    _ = @import("html/conformance_tests.zig");
}
