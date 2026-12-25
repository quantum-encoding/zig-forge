//! Regular expressions in linear time. See README.md.

pub const Regex = @import("Regex.zig");
pub const Scratch = Regex.Scratch;
pub const Stream = Regex.Stream;
pub const Iterator = Regex.Iterator;
pub const Options = Regex.Options;
pub const Limits = Regex.Limits;
pub const Input = Regex.Input;
pub const Match = Regex.Match;
pub const Span = Regex.Span;
pub const Error = Regex.Error;

pub const compile = Regex.compile;
pub const compileSet = Regex.compileSet;
pub const quote = Regex.quote;

/// What is wrong with a pattern.
pub fn describe(e: Error) []const u8 {
    return switch (e) {
        error.OutOfMemory => "out of memory",
        error.PatternTooBig => "the pattern is too big",
        error.NestingTooDeep => "groups are nested too deeply",
        error.NotUtf8 => "the pattern is not UTF-8",
        error.MissingParen => "missing )",
        error.UnexpectedParen => "unexpected )",
        error.MissingBracket => "missing ]",
        error.BadEscape => "invalid escape sequence",
        error.BadClassName => "unknown character class",
        error.BadClassRange => "invalid character class range",
        error.BadGroupName => "invalid or repeated group name",
        error.BadFlag => "invalid group flag",
        error.BadRepeatSize => "invalid repeat count",
        error.RepeatOfRepeat => "a repetition directly after another",
        error.NothingToRepeat => "nothing to repeat",
        error.TrailingBackslash => "backslash at the end",
    };
}

test {
    _ = @import("unicode.zig");
    _ = @import("tests.zig");
}
