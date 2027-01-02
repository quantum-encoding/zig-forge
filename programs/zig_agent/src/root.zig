//! zig_agent: a pure-Zig agent runtime. See README.md for the host interface.

pub const json = @import("json.zig");
pub const os = @import("agent_os");
pub const types = @import("types.zig");
pub const events = @import("events.zig");
pub const xml = @import("xml.zig");
pub const stream = @import("stream.zig");
pub const dialects = @import("dialects.zig");
pub const endpoint = @import("endpoint.zig");
pub const host = @import("host.zig");
pub const transport = @import("transport.zig");
pub const schema = @import("schema.zig");
pub const tools = @import("tools.zig");
pub const pricing = @import("pricing.zig");
pub const session = @import("session.zig");
pub const guard = @import("guard.zig");
pub const permissions = @import("permissions.zig");
pub const compaction = @import("compaction.zig");
pub const agent = @import("agent.zig");
pub const workspace = @import("workspace.zig");
pub const builtins = @import("builtins.zig");
pub const exec = @import("exec.zig");
pub const helpers = @import("helpers.zig");
pub const webpage = @import("webpage.zig");
pub const context = @import("context.zig");
pub const adk = @import("adk.zig");

pub const Agent = agent.Agent;

test {
    _ = @import("wires_test.zig");
    @import("std").testing.refAllDecls(@This());
}
