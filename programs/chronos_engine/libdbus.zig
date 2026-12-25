//! Hand bindings for the part of libdbus (dbus/dbus.h) that the chronos programs use. Zig 0.17
//! has no @cImport. `zig build check-bindings` compares all of it with the installed header.

pub const DBusConnection = opaque {};
pub const DBusMessage = opaque {};
/// Opaque here as it was under @cImport, because the C struct has bit-fields.
/// `dbus_bindings.DBusError` has its layout.
pub const DBusError = opaque {};

/// Caller-allocated, so its size matters; libdbus owns the contents.
pub const DBusMessageIter = extern struct {
    dummy1: ?*anyopaque,
    dummy2: ?*anyopaque,
    dummy3: u32,
    dummy4: c_int,
    dummy5: c_int,
    dummy6: c_int,
    dummy7: c_int,
    dummy8: c_int,
    dummy9: c_int,
    dummy10: c_int,
    dummy11: c_int,
    pad1: c_int,
    pad2: ?*anyopaque,
    pad3: ?*anyopaque,
};

pub const dbus_bool_t = u32;
pub const dbus_uint32_t = c_uint;

pub const DBUS_BUS_SESSION: c_int = 0;
pub const DBUS_BUS_SYSTEM: c_int = 1;

pub const DBUS_NAME_FLAG_ALLOW_REPLACEMENT: c_int = 0x1;
pub const DBUS_NAME_FLAG_REPLACE_EXISTING: c_int = 0x2;
pub const DBUS_NAME_FLAG_DO_NOT_QUEUE: c_int = 0x4;
pub const DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER: c_int = 1;

pub const DBUS_TYPE_STRING: c_int = 's';
pub const DBUS_TYPE_UINT32: c_int = 'u';
pub const DBUS_TYPE_UINT64: c_int = 't';

pub extern "c" fn dbus_error_init(err: ?*DBusError) void;
pub extern "c" fn dbus_error_free(err: ?*DBusError) void;
pub extern "c" fn dbus_error_is_set(err: ?*const DBusError) dbus_bool_t;

pub extern "c" fn dbus_bus_get(bus_type: c_uint, err: ?*DBusError) ?*DBusConnection;
pub extern "c" fn dbus_bus_request_name(conn: ?*DBusConnection, name: [*c]const u8, flags: c_uint, err: ?*DBusError) c_int;

pub extern "c" fn dbus_connection_flush(conn: ?*DBusConnection) void;
pub extern "c" fn dbus_connection_pop_message(conn: ?*DBusConnection) ?*DBusMessage;
pub extern "c" fn dbus_connection_read_write_dispatch(conn: ?*DBusConnection, timeout_ms: c_int) dbus_bool_t;
pub extern "c" fn dbus_connection_send(conn: ?*DBusConnection, msg: ?*DBusMessage, serial: ?*dbus_uint32_t) dbus_bool_t;
pub extern "c" fn dbus_connection_send_with_reply_and_block(conn: ?*DBusConnection, msg: ?*DBusMessage, timeout_ms: c_int, err: ?*DBusError) ?*DBusMessage;
pub extern "c" fn dbus_connection_unref(conn: ?*DBusConnection) void;

pub extern "c" fn dbus_message_is_method_call(msg: ?*DBusMessage, interface: [*c]const u8, method: [*c]const u8) dbus_bool_t;
pub extern "c" fn dbus_message_new_error(reply_to: ?*DBusMessage, name: [*c]const u8, text: [*c]const u8) ?*DBusMessage;
pub extern "c" fn dbus_message_new_method_call(service: [*c]const u8, path: [*c]const u8, interface: [*c]const u8, method: [*c]const u8) ?*DBusMessage;
pub extern "c" fn dbus_message_new_method_return(call: ?*DBusMessage) ?*DBusMessage;
pub extern "c" fn dbus_message_new_signal(path: [*c]const u8, interface: [*c]const u8, name: [*c]const u8) ?*DBusMessage;
pub extern "c" fn dbus_message_unref(msg: ?*DBusMessage) void;

pub extern "c" fn dbus_message_iter_append_basic(iter: ?*DBusMessageIter, arg_type: c_int, value: ?*const anyopaque) dbus_bool_t;
pub extern "c" fn dbus_message_iter_get_basic(iter: ?*DBusMessageIter, value: ?*anyopaque) void;
pub extern "c" fn dbus_message_iter_init(msg: ?*DBusMessage, iter: ?*DBusMessageIter) dbus_bool_t;
pub extern "c" fn dbus_message_iter_init_append(msg: ?*DBusMessage, iter: ?*DBusMessageIter) void;
pub extern "c" fn dbus_message_iter_next(iter: ?*DBusMessageIter) dbus_bool_t;
