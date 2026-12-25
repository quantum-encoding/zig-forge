//! zfirewall: a stateful packet filter core. Give it IP packets, a direction and the time;
//! it answers accept or drop, and why. No I/O, no allocation, fixed memory.

pub const types = @import("types.zig");
pub const packet = @import("packet.zig");
pub const tcp = @import("tcp.zig");
pub const limit = @import("limit.zig");
pub const table = @import("table.zig");
pub const lang = @import("lang.zig");
pub const conntrack = @import("conntrack.zig");
pub const fragments = @import("fragments.zig");
pub const firewall = @import("firewall.zig");

pub const describe = @import("describe.zig");

pub const Firewall = firewall.Firewall;
pub const Memory = firewall.Memory;
pub const Storage = firewall.Storage;
pub const Meta = firewall.Meta;
pub const Decision = firewall.Decision;
pub const Trace = firewall.Trace;
pub const Existing = firewall.Existing;
pub const Table = table.Table;
pub const Report = lang.Report;
pub const compile = lang.compile;
pub const Addr = types.Addr;
pub const Iface = types.Iface;
pub const Direction = types.Direction;
pub const Verdict = types.Verdict;
pub const Reason = types.Reason;
pub const State = types.State;

test {
    _ = types;
    _ = @import("pcap.zig");
    _ = @import("lang_test.zig");
    _ = @import("tcp_test.zig");
    _ = @import("firewall_test.zig");
    _ = @import("audit_test.zig");
}
