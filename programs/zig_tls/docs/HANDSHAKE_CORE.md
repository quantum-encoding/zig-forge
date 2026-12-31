# The handshake core of zig_tls

`Handshake` takes the client's handshake bytes per encryption level and returns ordered events. It does no I/O, and it takes its allocator, randomness and clock from the caller.

```zig
const tls = @import("zig_tls");

var hs = tls.Handshake.init(gpa, &config, .{ .transport = .{ .quic = .{} } });
defer hs.deinit(); // wipes every secret

// `bytes`: the next in-order piece of that level's CRYPTO stream, cut anywhere.
hs.feed(level, bytes) catch return closeConnection(0x0100 + @as(u16, @intFromEnum(hs.alert().?)));
while (hs.nextEvent()) |event| switch (event) {
    .peer_transport_parameters => |blob| {},   // the client's 0x39 extension; valid until deinit
    .need_transport_parameters => {            // paused before ServerHello
        try hs.setTransportParameters(ours);   // then keep draining events
    },
    .write => |w| {},                          // w.bytes into w.level's CRYPTO stream
    .secret => |s| {},                         // s.level, s.side, s.suite, s.secret.slice()
    .complete => {},                           // the client's Finished checked out
};
```

| Name | What it is |
|---|---|
| `Handshake.init(gpa, *const Config, HandshakeOptions)` | One connection. `Config` is shared and read-only. |
| `feed(Level, []const u8) Error!void` | Client bytes in. Bounded by `Config.max_message_len`. Drain events before the next call. |
| `nextEvent() ?Event` | Events in the order they must be acted on. |
| `setTransportParameters([]const u8) Error!void` | Answers `need_transport_parameters`. Or set `.quic.transport_parameters` up front and the pause never happens. |
| `alert() ?AlertDescription` | After an error: the TLS alert code (`enum(u8)`). |
| `alpn()`, `serverName()`, `suite`, `resumed` | What was negotiated; valid from the first `secret` event. |
| `exportKeyingMaterial(label, context, out)` | RFC 8446 section 7.5, once complete. |
| `updateKeys(ask_peer)` | TLS KeyUpdate; an error in QUIC mode. |
| `Level` | `initial`, `handshake`, `application` |
| `Side` | `client`, `server`: whose sending the secret protects |
| `Secret` | 32 or 48 bytes, `slice()` |
| `expandLabel(Hash, secret, label, context, out)` | HKDF-Expand-Label, for `"quic key"`, `"quic iv"`, `"quic hp"`, `"quic ku"`. `suite.hash()` gives the `Hash`. |

Event order for a full handshake: `write initial` (ServerHello), `secret handshake server`, `secret handshake client`, `write handshake` (EncryptedExtensions to Finished), `secret application server`; then after the client's Finished `secret application client`, `complete`, and, with ticket keys configured, `write application` (NewSessionTicket). A HelloRetryRequest is one more `write initial` before all that.

QUIC mode (`.transport = .quic`) follows RFC 9001: a non-empty `legacy_session_id` is refused (`illegal_parameter`), a missing `quic_transport_parameters` is `missing_extension`, no ALPN overlap or no ALPN at all is `no_application_protocol`, a TLS KeyUpdate is `unexpected_message`, and tickets never carry `max_early_data_size`. ChangeCipherSpec belongs to the record layer, so it does not exist here.

`ClientHandshake` has the same shape. `init(gpa, *const ClientConfig, ClientOptions)`, then `start()` queues the ClientHello; `.transport = .{ .quic = our_transport_parameters }`. Its events: `write initial`; after the ServerHello `secret handshake server` and `client`; then, once the server's certificate and Finished check out, `peer_transport_parameters`, `write handshake`, `secret application server` and `client`, `complete`.

Rules for the caller: act on events in order; copy or use a `secret` before the next call; do not move the `Handshake` while events are pending.
