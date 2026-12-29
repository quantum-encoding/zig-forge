//! The standard and class requests this stack sends (USB 2.0 §9.4, §11.24; USB 3.2 §10.16;
//! HID 1.11 §7; Bulk-Only Transport §3).

const Setup = @import("hcd.zig").Setup;

pub const get_status: u8 = 0;
pub const clear_feature: u8 = 1;
pub const set_feature: u8 = 3;
pub const set_address: u8 = 5;
pub const get_descriptor: u8 = 6;
pub const set_configuration: u8 = 9;
pub const set_interface: u8 = 11;
pub const set_hub_depth: u8 = 12;

pub const hid_set_report: u8 = 9;
pub const hid_set_idle: u8 = 10;
pub const hid_set_protocol: u8 = 11;

pub const cdc_send_encapsulated: u8 = 0x00;
pub const cdc_get_encapsulated: u8 = 0x01;
pub const cdc_set_packet_filter: u8 = 0x43;

pub const msc_reset: u8 = 0xff;
pub const msc_get_max_lun: u8 = 0xfe;

/// Hub port features (USB 2.0 table 11-17, USB 3.2 table 10-17).
pub const PortFeature = struct {
    pub const enable: u16 = 1;
    pub const reset: u16 = 4;
    pub const power: u16 = 8;
    pub const c_connection: u16 = 16;
    pub const bh_reset: u16 = 28;
    pub const c_enable: u16 = 17;
    pub const c_suspend: u16 = 18;
    pub const c_over_current: u16 = 19;
    pub const c_reset: u16 = 20;
    pub const c_link_state: u16 = 25;
    pub const c_config_error: u16 = 26;
    pub const c_bh_reset: u16 = 29;
};

pub fn getDescriptor(kind: u8, index: u8, language: u16, length: u16) Setup {
    return .{ .request_type = 0x80, .request = get_descriptor, .value = @as(u16, kind) << 8 | index, .index = language, .length = length };
}

pub fn getInterfaceDescriptor(kind: u8, interface: u8, length: u16) Setup {
    return .{ .request_type = 0x81, .request = get_descriptor, .value = @as(u16, kind) << 8, .index = interface, .length = length };
}

pub fn setConfiguration(value: u8) Setup {
    return .{ .request_type = 0x00, .request = set_configuration, .value = value };
}

pub fn setInterface(interface: u8, alternate: u8) Setup {
    return .{ .request_type = 0x01, .request = set_interface, .value = alternate, .index = interface };
}

pub fn clearEndpointHalt(endpoint: u8) Setup {
    return .{ .request_type = 0x02, .request = clear_feature, .value = 0, .index = endpoint };
}

pub fn getHubDescriptor(kind: u8, length: u16) Setup {
    return .{ .request_type = 0xa0, .request = get_descriptor, .value = @as(u16, kind) << 8, .length = length };
}

pub fn setHubDepth(depth: u8) Setup {
    return .{ .request_type = 0x20, .request = set_hub_depth, .value = depth };
}

pub fn getPortStatus(port: u8) Setup {
    return .{ .request_type = 0xa3, .request = get_status, .index = port, .length = 4 };
}

pub fn setPortFeature(port: u8, feature: u16) Setup {
    return .{ .request_type = 0x23, .request = set_feature, .value = feature, .index = port };
}

pub fn clearPortFeature(port: u8, feature: u16) Setup {
    return .{ .request_type = 0x23, .request = clear_feature, .value = feature, .index = port };
}

pub fn setProtocol(interface: u8, protocol: u16) Setup {
    return .{ .request_type = 0x21, .request = hid_set_protocol, .value = protocol, .index = interface };
}

pub fn setIdle(interface: u8) Setup {
    return .{ .request_type = 0x21, .request = hid_set_idle, .index = interface };
}

pub fn setOutputReport(interface: u8, report_id: u8, length: u16) Setup {
    return .{ .request_type = 0x21, .request = hid_set_report, .value = 0x0200 | @as(u16, report_id), .index = interface, .length = length };
}

/// RNDIS sends its questions this way, and fetches the answers.
pub fn sendEncapsulated(interface: u8, length: u16) Setup {
    return .{ .request_type = 0x21, .request = cdc_send_encapsulated, .index = interface, .length = length };
}

pub fn getEncapsulated(interface: u8, length: u16) Setup {
    return .{ .request_type = 0xa1, .request = cdc_get_encapsulated, .index = interface, .length = length };
}

/// ECM: which frames the card passes on.
pub fn setPacketFilter(interface: u8, filter: u16) Setup {
    return .{ .request_type = 0x21, .request = cdc_set_packet_filter, .value = filter, .index = interface };
}

pub fn massStorageReset(interface: u8) Setup {
    return .{ .request_type = 0x21, .request = msc_reset, .index = interface };
}

pub fn getMaxLun(interface: u8) Setup {
    return .{ .request_type = 0xa1, .request = msc_get_max_lun, .index = interface, .length = 1 };
}
