//! An authenticator behind a transport: `ctaphid.Channel`, `ctap` and `pin` put together.
//! The caller brings a transport, a clock and randomness. Each call returns when the
//! authenticator has answered, the user was asked in vain, or the time is up.

const std = @import("std");
const cbor = @import("cbor.zig");
const ctap = @import("ctap.zig");
const ctaphid = @import("ctaphid.zig");
const pin = @import("pin.zig");
const secureZero = std.crypto.secureZero;

/// What moves reports. With `programs/zig_usb`, and with any other stack that must not block,
/// use `ctaphid.Channel` itself.
pub const Transport = struct {
    context: *anyopaque,
    /// The size of its reports, without a report number: at least 8, at most 64.
    report_size: u8 = ctaphid.max_report,
    writeReport: *const fn (context: *anyopaque, report: []const u8) error{TransportFailed}!void,
    /// The next report, or null if there is none within the time.
    readReport: *const fn (context: *anyopaque, buffer: *[ctaphid.max_report]u8, timeout_ms: u32) error{TransportFailed}!?[]const u8,
    /// A clock that never goes back.
    nowMs: *const fn (context: *anyopaque) u64,
    random: *const fn (context: *anyopaque, buffer: []u8) void,
};

pub const Error = ctaphid.Channel.Error || ctap.ResponseError || pin.Error || pin.PinError || error{
    TransportFailed,
    /// No answer in time.
    TimedOut,
    /// The authenticator is a U2F one, or something else.
    NotCtap2,
    /// The transport refused the message: `refusal` says why.
    Refused,
    /// The authenticator refused the request: `status` says why.
    Status,
    /// See `ctap.RequestError`.
    BadRequest,
    /// The request is longer than the authenticator or the buffer takes.
    RequestTooLong,
    /// The authenticator has no such feature, or it is not set up: a PIN, verification of the
    /// user, or a PIN protocol known here.
    NotSupported,
};

pub const Options = struct {
    /// For requests that need no user.
    timeout_ms: u32 = 5_000,
    /// For those that do.
    user_timeout_ms: u32 = 60_000,
    /// Called when the authenticator says what it waits for; false gives the request up.
    progress: ?*const fn (context: *anyopaque, state: ctaphid.KeepAlive) bool = null,
};

/// The most CTAPHID can carry, and so enough for any request or response.
pub const max_message = ctaphid.maxMessage(ctaphid.max_report);

pub const Authenticator = struct {
    transport: Transport,
    options: Options,
    channel: ctaphid.Channel,
    info: ctap.Info = undefined,
    /// The channel must be opened anew before the next request.
    stale: bool = false,
    status: ctap.Status = .ok,
    refusal: ctaphid.Refusal = .other,
    /// The last getAssertion asked for the user to be verified, and so for what follows it.
    verification: bool = false,
    request: [max_message]u8 = undefined,
    response: [max_message]u8 = undefined,
    /// What `info` points into.
    info_bytes: [2048]u8 = undefined,

    /// Opens a channel and asks what the authenticator can do. `a` must not move afterwards.
    pub fn open(a: *Authenticator, transport: Transport, options: Options) Error!void {
        a.* = .{ .transport = transport, .options = options, .channel = .{ .buffer = undefined, .report_size = transport.report_size } };
        a.channel.buffer = &a.response;
        try a.openChannel();
        if (!a.channel.capabilities.cbor) return error.NotCtap2;
        try a.refresh();
    }

    /// Reads `info` again, which changes with a PIN.
    pub fn refresh(a: *Authenticator) Error!void {
        const bytes = try a.command(ctap.get_info, false);
        if (bytes.len > a.info_bytes.len) return error.BadResponse;
        @memcpy(a.info_bytes[0..bytes.len], bytes);
        a.info = try .parse(a.info_bytes[0..bytes.len]);
        if (!a.info.fido_2_0 and !a.info.fido_2_1) return error.NotCtap2;
    }

    /// Erases what may be left of requests and responses.
    pub fn close(a: *Authenticator) void {
        secureZero(u8, &a.request);
        secureZero(u8, &a.response);
    }

    fn openChannel(a: *Authenticator) Error!void {
        var nonce: [8]u8 = undefined;
        a.transport.random(a.transport.context, &nonce);
        var packets = a.channel.open(nonce);
        // An authenticator that was unplugged meanwhile knows its old channels no more.
        errdefer a.channel.id = ctaphid.broadcast;
        try a.write(&packets);
        switch (try a.wait(a.options.timeout_ms, false)) {
            .opened => {},
            else => return error.BadPacket,
        }
    }

    fn write(a: *Authenticator, packets: *ctaphid.Packets) Error!void {
        var buffer: [ctaphid.max_report]u8 = undefined;
        while (packets.next(&buffer)) |report| try a.transport.writeReport(a.transport.context, report);
    }

    /// The event that ends the request: `opened` or `message`.
    fn wait(a: *Authenticator, timeout_ms: u32, can_cancel: bool) Error!ctaphid.Channel.Received {
        const t = a.transport;
        var end = t.nowMs(t.context) + timeout_ms;
        var cancelled = false;
        while (true) {
            const now = t.nowMs(t.context);
            var stop = now >= end;
            if (!stop) {
                var buffer: [ctaphid.max_report]u8 = undefined;
                const report = try t.readReport(t.context, &buffer, @intCast(end - now)) orelse continue;
                const received = try a.channel.receive(report);
                switch (received) {
                    .nothing => {},
                    .keepalive => |state| if (a.options.progress) |f| {
                        stop = !cancelled and !f(t.context, state);
                    },
                    .refused => |why| {
                        a.refusal = why;
                        return error.Refused;
                    },
                    .message, .opened => return if (cancelled) error.TimedOut else received,
                }
            }
            if (!stop) continue;
            if (cancelled or !can_cancel) return error.TimedOut;
            // Have it stop waiting for the user, and take its answer off the wire.
            cancelled = true;
            var packets = a.channel.cancel();
            try a.write(&packets);
            end = t.nowMs(t.context) + 1_000;
        }
    }

    fn exchange(a: *Authenticator, kind: ctaphid.Command, payload: []const u8, user: bool) Error![]const u8 {
        if (a.stale) try a.openChannel();
        // Whatever goes wrong, a new channel is how to begin again.
        a.stale = true;
        var packets = a.channel.start(kind, payload) catch |e| switch (e) {
            error.NotOpen => return error.BadPacket,
            error.RequestTooLong => {
                a.stale = false;
                return error.RequestTooLong;
            },
        };
        try a.write(&packets);
        const received = a.wait(if (user) a.options.user_timeout_ms else a.options.timeout_ms, kind == .cbor) catch |e| {
            if (e == error.Refused) a.stale = false;
            return e;
        };
        a.stale = false;
        return switch (received) {
            .message => |m| m,
            else => error.BadPacket,
        };
    }

    /// Sends a CTAP2 request and gives the CBOR of the answer, which is good until the next one.
    /// `user`: whether the authenticator may have to wait for its user.
    pub fn command(a: *Authenticator, request: []const u8, user: bool) Error![]const u8 {
        a.status = .ok;
        const status, const bytes = try ctap.split(try a.exchange(.cbor, request, user));
        a.status = status;
        return if (status == .ok) bytes else error.Status;
    }

    /// The same for a request written to `a.request`.
    fn send(a: *Authenticator, request: ctap.RequestError![]const u8, user: bool) Error![]const u8 {
        const bytes = request catch |e| return switch (e) {
            error.NoSpaceLeft => error.RequestTooLong,
            error.BadRequest => error.BadRequest,
        };
        if (bytes.len > a.info.max_message) return error.RequestTooLong;
        return a.command(bytes, user);
    }

    /// Sends bytes to and fro.
    pub fn ping(a: *Authenticator, bytes: []const u8) Error!void {
        if (!std.mem.eql(u8, bytes, try a.exchange(.ping, bytes, false))) return error.BadResponse;
    }

    /// Makes the authenticator show itself, if it can.
    pub fn wink(a: *Authenticator) Error!void {
        if (!a.channel.capabilities.wink) return error.NotSupported;
        _ = try a.exchange(.wink, "", false);
    }

    /// Deletes every credential and the PIN. Most authenticators allow it only in the first
    /// seconds after they were plugged in, and after a touch.
    pub fn reset(a: *Authenticator) Error!void {
        _ = try a.command(ctap.reset, true);
        try a.refresh();
    }

    /// Waits for a touch, to find out which of several authenticators the user means.
    pub fn select(a: *Authenticator) Error!void {
        if (!a.info.fido_2_1) return error.NotSupported;
        _ = try a.command(ctap.selection, true);
    }

    /// Attempts left, and whether it must be unplugged before the next.
    pub fn pinRetries(a: *Authenticator) Error!struct { count: u64, power_cycle: bool } {
        const r: ctap.PinResponse = try .parse(try a.send(ctap.client_pin.pinRetries(&a.request), false));
        return .{ .count = r.pin_retries orelse return error.BadResponse, .power_cycle = r.power_cycle };
    }

    pub fn uvRetries(a: *Authenticator) Error!u64 {
        const r: ctap.PinResponse = try .parse(try a.send(ctap.client_pin.uvRetries(&a.request), false));
        return r.uv_retries orelse error.BadResponse;
    }

    fn agree(a: *Authenticator) Error!pin.Secret {
        const protocol = a.info.protocol orelse return error.NotSupported;
        const r: ctap.PinResponse = try .parse(try a.send(ctap.client_pin.keyAgreement(&a.request, protocol), false));
        const peer = r.key_agreement orelse return error.BadResponse;
        var private: [32]u8 = undefined;
        defer secureZero(u8, &private);
        a.transport.random(a.transport.context, &private);
        return .agree(protocol, peer, &private);
    }

    /// Sets the first PIN. `new` is UTF-8 in Normalization Form C.
    pub fn setPin(a: *Authenticator, new: []const u8) Error!void {
        if (a.info.client_pin == null) return error.NotSupported;
        var text = try pin.padded(new, a.info.min_pin_length);
        defer secureZero(u8, &text);
        var secret = try a.agree();
        defer secret.erase();
        var iv: [16]u8 = undefined;
        a.transport.random(a.transport.context, &iv);
        _ = try a.send(ctap.client_pin.setPin(&a.request, &secret, &text, &iv), false);
        try a.refresh();
    }

    /// Both are UTF-8 in Normalization Form C.
    pub fn changePin(a: *Authenticator, current: []const u8, new: []const u8) Error!void {
        if (a.info.client_pin != true) return error.NotSupported;
        try pin.check(current, 0);
        var text = try pin.padded(new, a.info.min_pin_length);
        defer secureZero(u8, &text);
        var secret = try a.agree();
        defer secret.erase();
        var ivs: [2][16]u8 = undefined;
        for (&ivs) |*iv| a.transport.random(a.transport.context, iv);
        _ = try a.send(ctap.client_pin.changePin(&a.request, &secret, current, &text, &ivs), false);
        try a.refresh();
    }

    /// A token for `permissions` at `rp_id`, for the PIN. A wrong PIN is `error.Status` with
    /// `status` `pin_invalid` and costs an attempt: never try again without asking the user.
    /// The caller erases the token. It serves for one credential or assertion.
    pub fn tokenFromPin(a: *Authenticator, text: []const u8, permissions: ctap.Permissions, rp_id: ?[]const u8) Error!pin.Token {
        if (a.info.client_pin != true) return error.NotSupported;
        try pin.check(text, 0);
        var secret = try a.agree();
        defer secret.erase();
        var iv: [16]u8 = undefined;
        a.transport.random(a.transport.context, &iv);
        const request = if (a.info.pin_uv_auth_token == true)
            ctap.client_pin.tokenUsingPin(&a.request, &secret, text, &iv, permissions, rp_id)
        else
            ctap.client_pin.pinToken(&a.request, &secret, text, &iv);
        return token(&secret, try a.send(request, true));
    }

    /// A token for which the authenticator verifies the user itself, by a fingerprint say.
    pub fn tokenFromUv(a: *Authenticator, permissions: ctap.Permissions, rp_id: ?[]const u8) Error!pin.Token {
        if (a.info.user_verification != true or a.info.pin_uv_auth_token != true) return error.NotSupported;
        var secret = try a.agree();
        defer secret.erase();
        return token(&secret, try a.send(ctap.client_pin.tokenUsingUv(&a.request, &secret, permissions, rp_id), true));
    }

    fn token(secret: *const pin.Secret, bytes: []const u8) Error!pin.Token {
        const r: ctap.PinResponse = try .parse(bytes);
        return secret.openToken(r.token orelse return error.BadResponse);
    }

    /// Makes a credential. With a token, `request.auth` is filled in. The result is good until
    /// the next request.
    pub fn makeCredential(a: *Authenticator, request: ctap.MakeCredential, with: ?*const pin.Token) Error!ctap.Created {
        var r = request;
        if (with) |t| r.auth = .{ .mac = t.authenticate(&.{r.client_data_hash}), .protocol = t.protocol };
        const created: ctap.Created = try .parse(try a.send(r.encode(&a.request), true), &r);
        if ((with != null or request.user_verification) and !created.data.flags.user_verified) return error.BadResponse;
        return created;
    }

    /// Signs with a credential. With a token, `request.auth` is filled in. The result is good
    /// until the next request. If it says that there are more credentials, `nextAssertion`
    /// gives them, one for each call.
    pub fn getAssertion(a: *Authenticator, request: ctap.GetAssertion, with: ?*const pin.Token) Error!ctap.Assertion {
        var r = request;
        if (with) |t| r.auth = .{ .mac = t.authenticate(&.{r.client_data_hash}), .protocol = t.protocol };
        a.verification = with != null or request.user_verification;
        return a.checked(try .parse(try a.send(r.encode(&a.request), true), &r));
    }

    pub fn nextAssertion(a: *Authenticator, request: ctap.GetAssertion) Error!ctap.Assertion {
        return a.checked(try .parse(try a.command(ctap.get_next_assertion, false), &request));
    }

    fn checked(a: *const Authenticator, assertion: ctap.Assertion) Error!ctap.Assertion {
        return if (a.verification and !assertion.data.flags.user_verified) error.BadResponse else assertion;
    }
};
