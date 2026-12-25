// Stripe payments — credit-pack purchase + webhook crediting.
//
//   POST /qai/v1/credits/purchase   (auth)   → Stripe Checkout Session URL
//   POST /qai/v1/webhooks/stripe     (public) → credits the account on
//                                               checkout.session.completed
//
// Ports the Go gateway's credit flow, using the Stripe REST API directly
// (the Stripe API is form-encoded, Bearer-auth with the secret key). The
// purchase handler creates a one-time Checkout Session with inline price_data
// (no pre-created Price IDs needed — same as the dropship sites) and stamps
// {user_id, pack_id, ticks} into the session metadata. The webhook verifies
// the Stripe-Signature HMAC over the RAW body, then on
// checkout.session.completed reads the signed metadata and credits the
// account by `ticks`.
//
// SECURITY (money path):
//  - Webhook signature: HMAC-SHA256 over "<t>.<rawbody>" with
//    STRIPE_WEBHOOK_SECRET, compared to the header's v1 in CONSTANT TIME
//    (std.crypto.timing_safe.eql) — EQL-FOR-SECRETS. An unsigned/forged event
//    is rejected before any crediting.
//  - The signed timestamp must be within 5 minutes of this server's clock,
//    Stripe's own default. Stripe signs every retry afresh.
//  - `ticks` is trusted only AFTER signature verification: we set it at
//    session creation and Stripe signs the event that echoes it back.
//  - Idempotency: each Stripe session id credits at most once. The store
//    writes the id and the credit as one WAL entry; when it cannot, the answer
//    is a 500 and Stripe sends the event again.

const std = @import("std");
const http = std.http;
const hs = @import("http-sentinel");
const json_util = @import("json.zig");
const router = @import("router.zig");
const store_mod = @import("store/store.zig");
const types = @import("store/types.zig");
const ledger_mod = @import("ledger.zig");
const Response = router.Response;

const TICKS_PER_USD: i64 = 10_000_000_000;

const Pack = struct { id: []const u8, label: []const u8, amount_usd: i64, ticks: i64 };
const PACKS = [_]Pack{
    .{ .id = "pack_5", .label = "£5 Starter", .amount_usd = 5, .ticks = 5 * TICKS_PER_USD },
    .{ .id = "pack_10", .label = "£10 Creator", .amount_usd = 10, .ticks = 10 * TICKS_PER_USD },
    .{ .id = "pack_25", .label = "£25 Builder", .amount_usd = 25, .ticks = 25 * TICKS_PER_USD },
    .{ .id = "pack_50", .label = "£50 Pro", .amount_usd = 50, .ticks = 50 * TICKS_PER_USD },
    .{ .id = "pack_100", .label = "£100 Team", .amount_usd = 100, .ticks = 100 * TICKS_PER_USD },
};

// ── POST /qai/v1/credits/purchase ────────────────────────────────────

const PurchaseRequest = struct {
    pack_id: []const u8 = "",
    success_url: ?[]const u8 = null,
    cancel_url: ?[]const u8 = null,
};

pub fn handlePurchase(
    request: *http.Server.Request,
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    auth: *const types.AuthContext,
) Response {
    const secret = hs.ai.getApiKeyFromEnv(environ_map, "STRIPE_SECRET_KEY") catch
        return errStatus(.service_unavailable, "payments not configured (STRIPE_SECRET_KEY unset)");

    const body = json_util.readBody(request, allocator, 64 * 1024) catch return errStatus(.bad_request, "read body");
    defer allocator.free(body);
    const parsed = std.json.parseFromSlice(PurchaseRequest, allocator, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return errStatus(.bad_request, "invalid JSON body");
    defer parsed.deinit();
    const req = parsed.value;

    const pack: Pack = blk: {
        for (PACKS) |p| if (std.mem.eql(u8, p.id, req.pack_id)) break :blk p;
        return errStatus(.bad_request, "unknown pack");
    };

    _ = secret; // checkout re-reads it
    return checkout(allocator, environ_map, .{
        .currency = "usd",
        .amount_cents = pack.amount_usd * 100,
        .product_label = pack.label,
        .product_prefix = "Quantum Encoding Credits — ",
        .success_url = req.success_url orelse "https://cosmicduck.dev/dashboard?purchase=success",
        .cancel_url = req.cancel_url orelse "https://cosmicduck.dev/dashboard?purchase=cancelled",
        .account_id = auth.account.id.slice(),
        .account_email = auth.account.email.slice(),
        .ticks = pack.ticks,
        .pack_id = pack.id,
    });
}

// ── Generic Checkout Session creation (reused by all app checkouts) ──

pub const CheckoutParams = struct {
    currency: []const u8,
    amount_cents: i64,
    product_label: []const u8,
    product_prefix: []const u8 = "",
    success_url: []const u8,
    cancel_url: []const u8,
    account_id: []const u8,
    account_email: []const u8,
    ticks: i64,
    pack_id: []const u8,
};

/// Create a Stripe Checkout Session (mode=payment, inline price_data) and
/// return { checkout_url, session_id, pack_id }. The session metadata carries
/// {user_id, pack_id, ticks} so the webhook credits the right account.
pub fn checkout(allocator: std.mem.Allocator, environ_map: *const std.process.Environ.Map, p: CheckoutParams) Response {
    const secret = hs.ai.getApiKeyFromEnv(environ_map, "STRIPE_SECRET_KEY") catch
        return errStatus(.service_unavailable, "payments not configured");

    var form = FormBuilder.init(allocator);
    defer form.deinit();
    form.add("mode", "payment") catch return errStatus(.internal_server_error, "build");
    form.add("success_url", p.success_url) catch return errStatus(.internal_server_error, "build");
    form.add("cancel_url", p.cancel_url) catch return errStatus(.internal_server_error, "build");
    form.add("line_items[0][quantity]", "1") catch return errStatus(.internal_server_error, "build");
    form.add("line_items[0][price_data][currency]", p.currency) catch return errStatus(.internal_server_error, "build");
    var cents_buf: [24]u8 = undefined;
    const cents = std.fmt.bufPrint(&cents_buf, "{d}", .{p.amount_cents}) catch return errStatus(.internal_server_error, "build");
    form.add("line_items[0][price_data][unit_amount]", cents) catch return errStatus(.internal_server_error, "build");
    var name_buf: [160]u8 = undefined;
    const prod_name = std.fmt.bufPrint(&name_buf, "{s}{s}", .{ p.product_prefix, p.product_label }) catch p.product_label;
    form.add("line_items[0][price_data][product_data][name]", prod_name) catch return errStatus(.internal_server_error, "build");
    if (p.account_email.len > 0) form.add("customer_email", p.account_email) catch return errStatus(.internal_server_error, "build");
    form.add("client_reference_id", p.account_id) catch return errStatus(.internal_server_error, "build");
    form.add("metadata[user_id]", p.account_id) catch return errStatus(.internal_server_error, "build");
    form.add("metadata[pack_id]", p.pack_id) catch return errStatus(.internal_server_error, "build");
    var ticks_buf: [24]u8 = undefined;
    const ticks_str = std.fmt.bufPrint(&ticks_buf, "{d}", .{p.ticks}) catch return errStatus(.internal_server_error, "build");
    form.add("metadata[ticks]", ticks_str) catch return errStatus(.internal_server_error, "build");
    const form_body = form.finish() catch return errStatus(.internal_server_error, "build");
    defer allocator.free(form_body);

    var client = hs.HttpClient.init(allocator) catch return errStatus(.internal_server_error, "http init");
    defer client.deinit();
    const auth_header = std.fmt.allocPrint(allocator, "Bearer {s}", .{secret}) catch return errStatus(.internal_server_error, "alloc");
    defer allocator.free(auth_header);
    const headers = [_]http.Header{
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
    };

    var resp = client.post("https://api.stripe.com/v1/checkout/sessions", &headers, form_body) catch
        return errStatus(.bad_gateway, "stripe request failed");
    defer resp.deinit();
    if (resp.status != .ok) return errStatus(.bad_gateway, "stripe rejected the checkout session");

    const Session = struct { id: []const u8 = "", url: []const u8 = "" };
    const sp = std.json.parseFromSlice(Session, allocator, resp.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return errStatus(.bad_gateway, "parse stripe response");
    defer sp.deinit();
    if (sp.value.url.len == 0) return errStatus(.bad_gateway, "stripe returned no checkout url");

    const out = std.json.Stringify.valueAlloc(allocator, .{
        .checkout_url = sp.value.url,
        .session_id = sp.value.id,
        .pack_id = p.pack_id,
    }, .{}) catch return errStatus(.internal_server_error, "serialize");
    return .{ .body = out };
}

// ── POST /qai/v1/account/billing-portal ──────────────────────────────

const PortalRequest = struct { return_url: ?[]const u8 = null };

/// Create a Stripe Billing Portal session. Resolves (creates) a customer for
/// the account's email, then opens a portal session.
pub fn handleBillingPortal(
    request: *http.Server.Request,
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    auth: *const types.AuthContext,
) Response {
    const secret = hs.ai.getApiKeyFromEnv(environ_map, "STRIPE_SECRET_KEY") catch
        return errStatus(.service_unavailable, "payments not configured");
    const body = json_util.readBody(request, allocator, 16 * 1024) catch return errStatus(.bad_request, "read body");
    defer allocator.free(body);
    const parsed = std.json.parseFromSlice(PortalRequest, allocator, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return errStatus(.bad_request, "invalid JSON body");
    defer parsed.deinit();
    const return_url = parsed.value.return_url orelse "https://cosmicduck.dev/dashboard";

    var client = hs.HttpClient.init(allocator) catch return errStatus(.internal_server_error, "http init");
    defer client.deinit();
    const auth_header = std.fmt.allocPrint(allocator, "Bearer {s}", .{secret}) catch return errStatus(.internal_server_error, "alloc");
    defer allocator.free(auth_header);
    const headers = [_]http.Header{
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
    };

    // Create (or reuse — Stripe dedups loosely by email at the dashboard) a
    // customer for this account, then open a portal session for it.
    var cust_form = FormBuilder.init(allocator);
    defer cust_form.deinit();
    cust_form.add("email", auth.account.email.slice()) catch return errStatus(.internal_server_error, "build");
    cust_form.add("metadata[user_id]", auth.account.id.slice()) catch return errStatus(.internal_server_error, "build");
    const cust_body = cust_form.finish() catch return errStatus(.internal_server_error, "build");
    defer allocator.free(cust_body);

    var cresp = client.post("https://api.stripe.com/v1/customers", &headers, cust_body) catch return errStatus(.bad_gateway, "stripe customer failed");
    const customer_id = blk: {
        defer cresp.deinit();
        if (cresp.status != .ok) return errStatus(.bad_gateway, "stripe rejected customer create");
        const C = struct { id: []const u8 = "" };
        const cp = std.json.parseFromSlice(C, allocator, cresp.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return errStatus(.bad_gateway, "parse customer");
        defer cp.deinit();
        if (cp.value.id.len == 0) return errStatus(.bad_gateway, "no customer id");
        break :blk allocator.dupe(u8, cp.value.id) catch return errStatus(.internal_server_error, "alloc");
    };
    defer allocator.free(customer_id);

    var portal_form = FormBuilder.init(allocator);
    defer portal_form.deinit();
    portal_form.add("customer", customer_id) catch return errStatus(.internal_server_error, "build");
    portal_form.add("return_url", return_url) catch return errStatus(.internal_server_error, "build");
    const portal_body = portal_form.finish() catch return errStatus(.internal_server_error, "build");
    defer allocator.free(portal_body);

    var presp = client.post("https://api.stripe.com/v1/billing_portal/sessions", &headers, portal_body) catch return errStatus(.bad_gateway, "stripe portal failed");
    defer presp.deinit();
    if (presp.status != .ok) return errStatus(.bad_gateway, "stripe rejected portal session");
    const P = struct { url: []const u8 = "" };
    const pp = std.json.parseFromSlice(P, allocator, presp.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return errStatus(.bad_gateway, "parse portal");
    defer pp.deinit();
    if (pp.value.url.len == 0) return errStatus(.bad_gateway, "no portal url");

    const out = std.json.Stringify.valueAlloc(allocator, .{ .portal_url = pp.value.url }, .{}) catch return errStatus(.internal_server_error, "serialize");
    return .{ .body = out };
}

// ── POST /qai/v1/webhooks/stripe (public; self-authenticating) ───────

pub fn handleWebhook(
    request: *http.Server.Request,
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *store_mod.Store,
    ledger: ?*ledger_mod.Ledger,
    environ_map: *const std.process.Environ.Map,
) Response {
    const secret = hs.ai.getApiKeyFromEnv(environ_map, "STRIPE_WEBHOOK_SECRET") catch
        return errStatus(.service_unavailable, "webhook not configured");

    // RAW body — the HMAC is computed over these exact bytes.
    const body = json_util.readBody(request, allocator, 1 * 1024 * 1024) catch return errStatus(.bad_request, "read body");
    defer allocator.free(body);

    const sig_header = headerValue(request, "stripe-signature") orelse return errStatus(.bad_request, "missing signature");
    const now_s = @divFloor(types.nowMs(io), std.time.ms_per_s);
    if (!webhookIsAuthentic(allocator, sig_header, body, secret, now_s)) {
        return .{ .status = .bad_request, .body = "{\"error\":\"invalid_signature\"}" };
    }

    return applyEvent(allocator, io, store, ledger, body);
}

/// Act on an event whose signature was verified.
fn applyEvent(allocator: std.mem.Allocator, io: std.Io, store: *store_mod.Store, ledger: ?*ledger_mod.Ledger, body: []const u8) Response {
    const Event = struct {
        type: []const u8 = "",
        data: struct {
            object: struct {
                id: []const u8 = "",
                metadata: struct {
                    user_id: []const u8 = "",
                    ticks: []const u8 = "",
                } = .{},
            } = .{},
        } = .{},
    };
    const ev = std.json.parseFromSlice(Event, allocator, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
        if (err == error.OutOfMemory) return errStatus(.internal_server_error, "out of memory");
        return .{ .status = .ok, .body = "{\"received\":true}" }; // ack unparseable to stop retries
    };
    defer ev.deinit();

    if (!std.mem.eql(u8, ev.value.type, "checkout.session.completed")) {
        return .{ .status = .ok, .body = "{\"received\":true}" }; // ignore other events
    }

    const obj = ev.value.data.object;
    const session_id = obj.id;
    const user_id = obj.metadata.user_id;
    const ticks = std.fmt.parseInt(i64, obj.metadata.ticks, 10) catch 0;
    if (user_id.len == 0 or ticks <= 0 or session_id.len == 0) {
        return .{ .status = .ok, .body = "{\"received\":true}" };
    }

    const payment = store_mod.Store.paymentKey(.stripe, session_id);
    const result = store.creditPayment(io, payment, user_id, ticks) catch |err| {
        std.log.warn("stripe: payment not credited: {s}", .{@errorName(err)});
        return errStatus(.internal_server_error, "credit failed");
    };
    if (result == .duplicate) return .{ .status = .ok, .body = "{\"received\":true,\"duplicate\":true}" };

    if (ledger) |l| {
        var balance_after: i64 = 0;
        if (store.getAccountLocked(user_id)) |acct| balance_after = acct.balance_ticks;
        l.recordCredit(io, user_id, ticks, balance_after, "stripe");
    }

    return .{ .status = .ok, .body = "{\"received\":true,\"credited\":true}" };
}

/// Largest distance between the signed timestamp and our clock, in seconds:
/// the default of Stripe's libraries (https://docs.stripe.com/webhooks).
const SIGNATURE_TOLERANCE_S = 300;

fn webhookIsAuthentic(allocator: std.mem.Allocator, sig_header: []const u8, body: []const u8, secret: []const u8, now_s: i64) bool {
    if (!verifySignature(allocator, sig_header, body, secret)) return false;
    const signed_at = std.fmt.parseInt(i64, signedTimestamp(sig_header) orelse return false, 10) catch return false;
    return @abs(@as(i128, now_s) - signed_at) <= SIGNATURE_TOLERANCE_S;
}

/// The `t=` item of the header, as signed.
fn signedTimestamp(sig_header: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, sig_header, ',');
    while (it.next()) |kv| if (std.mem.startsWith(u8, kv, "t=")) return kv[2..];
    return null;
}

/// Verify a Stripe-Signature header against the raw body. Header form:
/// "t=<unix>,v1=<hex>,v0=<hex>". HMAC-SHA256 over "<t>.<body>" with the
/// webhook secret must equal one of the v1 items (constant-time): while a
/// secret is being rolled Stripe sends one per active secret.
fn verifySignature(allocator: std.mem.Allocator, sig_header: []const u8, body: []const u8, secret: []const u8) bool {
    const t = signedTimestamp(sig_header) orelse return false;

    // signed_payload = "<t>.<body>"
    const signed = std.fmt.allocPrint(allocator, "{s}.{s}", .{ t, body }) catch return false;
    defer allocator.free(signed);

    const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, signed, secret);

    var it = std.mem.splitScalar(u8, sig_header, ',');
    while (it.next()) |kv| {
        if (!std.mem.startsWith(u8, kv, "v1=")) continue;
        const v1_hex = kv[3..];
        if (v1_hex.len != 64) continue; // SHA-256 hex
        // Decode v1 hex → 32 bytes, then constant-time compare (EQL-FOR-SECRETS).
        var received: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&received, v1_hex) catch continue;
        if (std.crypto.timing_safe.eql([32]u8, mac, received)) return true;
    }
    return false;
}

// ── Form encoder (application/x-www-form-urlencoded) ─────────────────

const FormBuilder = struct {
    buf: std.ArrayListUnmanaged(u8) = .empty,
    allocator: std.mem.Allocator,
    first: bool = true,

    fn init(allocator: std.mem.Allocator) FormBuilder {
        return .{ .allocator = allocator };
    }
    fn deinit(self: *FormBuilder) void {
        self.buf.deinit(self.allocator);
    }
    fn add(self: *FormBuilder, key: []const u8, value: []const u8) !void {
        if (!self.first) try self.buf.append(self.allocator, '&');
        self.first = false;
        try encode(&self.buf, self.allocator, key);
        try self.buf.append(self.allocator, '=');
        try encode(&self.buf, self.allocator, value);
    }
    fn finish(self: *FormBuilder) ![]u8 {
        return self.buf.toOwnedSlice(self.allocator);
    }
};

fn encode(buf: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, s: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (s) |c| {
        switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '_', '.', '~' => try buf.append(a, c),
            else => {
                try buf.append(a, '%');
                try buf.append(a, hex[c >> 4]);
                try buf.append(a, hex[c & 0x0F]);
            },
        }
    }
}

fn headerValue(request: *http.Server.Request, name: []const u8) ?[]const u8 {
    var it = request.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    }
    return null;
}

fn errStatus(status: http.Status, message: []const u8) Response {
    _ = message;
    return switch (status) {
        .bad_request => .{ .status = .bad_request, .body = "{\"error\":\"invalid_request\",\"message\":\"Stripe request rejected\"}" },
        .service_unavailable => .{ .status = .service_unavailable, .body = "{\"error\":\"unavailable\",\"message\":\"Payments are not configured on this server\"}" },
        .bad_gateway => .{ .status = .bad_gateway, .body = "{\"error\":\"payment_error\",\"message\":\"Stripe request failed\"}" },
        else => .{ .status = .internal_server_error, .body = "{\"error\":\"internal\",\"message\":\"Payment request failed\"}" },
    };
}

// ── Tests ────────────────────────────────────────────────────────────

test "Stripe webhook HMAC: RFC 4231 Test Case 7 vector accepts, tamper rejects" {
    // EXTERNAL-ANCHORED known-answer test on the money path. verifySignature
    // is what stands between a forged webhook and store.creditAccount; before
    // this test it had zero coverage and was not even reachable from
    // `zig build test`.
    //
    // Provenance: RFC 4231, "Identifiers and Test Vectors for HMAC-SHA-224,
    // HMAC-SHA-256, HMAC-SHA-384, and HMAC-SHA-512", Test Case 7. The key
    // (0xaa x131), the data, and the expected HMAC-SHA-256 digest are all
    // published verbatim in the RFC — none of these bytes were authored here.
    //
    // The RFC data string contains exactly one '.' after the word "data",
    // so we split it into the Stripe framing "<t>.<body>" (verifySignature
    // reconstructs "<t>.<body>" and HMACs it). If the framing, the digest,
    // or the constant-time compare is wrong, accept-on-match fails.
    const allocator = std.testing.allocator;

    const secret: [131]u8 = @splat(0xaa); // RFC 4231 TC7 key
    // RFC 4231 TC7 data = t ++ "." ++ body :
    //   "This is a test using a larger than block-size key and a larger than
    //    block-size data. The key needs to be hashed before being used by
    //    the HMAC algorithm."
    const t = "This is a test using a larger than block-size key and a larger than block-size data";
    const body = " The key needs to be hashed before being used by the HMAC algorithm.";
    // RFC 4231 TC7 HMAC-SHA-256 digest (hex), i.e. Stripe's v1.
    const v1 = "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2";
    const header = "t=" ++ t ++ ",v1=" ++ v1;

    // Positive path: genuine RFC digest must be accepted.
    try std.testing.expect(verifySignature(allocator, header, body, &secret));

    // Negative 1: tamper the body → MAC mismatch → reject.
    try std.testing.expect(!verifySignature(allocator, header, body ++ "X", &secret));

    // Negative 2: tamper v1 (flip the final nibble) → reject.
    const bad_v1 = "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e3";
    const bad_header = "t=" ++ t ++ ",v1=" ++ bad_v1;
    try std.testing.expect(!verifySignature(allocator, bad_header, body, &secret));

    // Negative 3: wrong secret → reject.
    const wrong_secret: [131]u8 = @splat(0xbb);
    try std.testing.expect(!verifySignature(allocator, header, body, &wrong_secret));

    // Negative 4: malformed header (no v1) → reject.
    try std.testing.expect(!verifySignature(allocator, "t=" ++ t, body, &secret));

    // Negative 5: v1 not 64 hex chars → reject before any HMAC work.
    try std.testing.expect(!verifySignature(allocator, "t=" ++ t ++ ",v1=deadbeef", body, &secret));
}

test "a webhook is accepted within five minutes of its signature, for either active secret" {
    const a = std.testing.allocator;
    const body = "{\"id\":\"evt_1\",\"type\":\"checkout.session.completed\"}";
    // openssl dgst -sha256 -hmac <secret> over "1700000000." ++ body (OpenSSL 4.1.1).
    const current = "a13d4b1f9003bc2fb6c06224e878b6056185eaa50d40e1e7dc05517f8af41d7b"; // whsec_test_secret
    const rolled = "d1f162c32f2ba1ce5fed78b2e844fa1c1475239d5a8f4a1693c70dae25d06ba2"; // whsec_old
    const t = 1_700_000_000;
    const both = "t=1700000000,v1=" ++ current ++ ",v1=" ++ rolled ++ ",v0=00";

    for ([_]i64{ t, t + 300, t - 300 }) |now| {
        try std.testing.expect(webhookIsAuthentic(a, both, body, "whsec_test_secret", now));
        try std.testing.expect(webhookIsAuthentic(a, both, body, "whsec_old", now));
    }
    for ([_]i64{ t + 301, t - 301, 0, std.math.minInt(i64), std.math.maxInt(i64) }) |now| {
        try std.testing.expect(!webhookIsAuthentic(a, both, body, "whsec_test_secret", now));
    }
    // The timestamp that is judged is the one that was signed.
    try std.testing.expect(!webhookIsAuthentic(a, "t=1700009000,v1=" ++ current, body, "whsec_test_secret", 1_700_009_000));
    try std.testing.expect(!webhookIsAuthentic(a, "t=1700000000,t=1700009000,v1=" ++ current, body, "whsec_test_secret", 1_700_009_000));
    try std.testing.expect(!webhookIsAuthentic(a, "t=1700000000,v0=" ++ current, body, "whsec_test_secret", t));
}

test "a completed checkout is credited once, also after a restart, and a failure is a 500" {
    const a = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "/tmp/zig_ai_stripe_test_{x}", .{std.testing.random_seed});
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const event =
        \\{"id":"evt_1","type":"checkout.session.completed","data":{"object":{"id":"cs_a","metadata":{"user_id":"u1","ticks":"7"}}}}
    ;
    {
        var store = store_mod.Store.init(a, dir);
        defer store.deinit();
        _ = store.recover(io);
        try std.testing.expectEqual(.internal_server_error, applyEvent(a, io, &store, null, event).status); // no such account
        try store.createAccount(io, .{ .id = types.FixedStr64.fromSlice("u1") });

        const good = store.wal.file_path;
        store.wal.file_path = "/nonexistent-directory/wal.log";
        try std.testing.expectEqual(.internal_server_error, applyEvent(a, io, &store, null, event).status);
        store.wal.file_path = good;
        try std.testing.expectEqual(0, store.getAccountLocked("u1").?.balance_ticks);

        try std.testing.expectEqualStrings("{\"received\":true,\"credited\":true}", applyEvent(a, io, &store, null, event).body);
    }
    var store = store_mod.Store.init(a, dir);
    defer store.deinit();
    _ = store.recover(io);
    const again = applyEvent(a, io, &store, null, event);
    try std.testing.expectEqual(.ok, again.status);
    try std.testing.expectEqualStrings("{\"received\":true,\"duplicate\":true}", again.body);
    try std.testing.expectEqual(7, store.getAccountLocked("u1").?.balance_ticks);
    var none = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectEqual(.internal_server_error, applyEvent(none.allocator(), io, &store, null, event).status);
}
