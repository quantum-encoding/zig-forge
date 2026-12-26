# Mutations

`tools/mutate.py ZIG WORKDIR` breaks one check at a time and runs the tests, which must fail. The 125 entries are in `tools/mutations.txt`; all of them turn a test red (Zig 0.17.0 with the forge's patches, x86_64 Linux, 26 December 2026). The tests are built in Debug for it, with 5 damaged copies of each vector where `zig build test` takes 1500, and one damaged copy of each recorded session where it takes 400.

Five checks had no test that noticed at first, and got one: bytes after a CBOR item, `max_depth` below the default, that a TPM's or an Android certificate's key is the credential's, the curve of a TPM key, and an unknown critical extension in a certificate that is itself an anchor. In the client two had none: that an account found without a credential ID names its user, and that a new credential says the user was verified when a token was sent.

| File | Check | Broken to | Red |
|---|---|---|---|
| `cbor.zig` | `24 => h.arg >= 24,` | `24 => true,` | repeated keys, however they are written |
| `cbor.zig` | `if (major == 7 and info == 24 and arg < 32) return error.Malformed;` | removed | RFC 8949 appendix F.1: items that are not well-formed |
| `cbor.zig` | `if (top.kind == .map and !top.key) return error.Malformed;` | removed | RFC 8949 appendix F.1: items that are not well-formed |
| `cbor.zig` | `(h.major != stack[depth - 1].major or h.indefinite())) return error.Malformed;` | `(h.major != stack[depth - 1].major)) return error.Malformed;` | RFC 8949 appendix F.1: items that are not well-formed |
| `cbor.zig` | `if (h.major == 3 and !std.unicode.utf8ValidateSlice(bytes[at..][0..len])) return error.InvalidUtf8;` | removed | deterministic form: key order, tags, depth |
| `cbor.zig` | `if (depth == max_depth) return error.TooDeep;` | `if (depth == max_nesting or max_depth == 0) return error.TooDeep;` | deterministic form: key order, tags, depth |
| `cbor.zig` | `.eq => return error.DuplicateKey,` | `.eq => {},` | repeated keys, however they are written |
| `cbor.zig` | `if (loose) top.pairwise = true;` | removed | repeated keys, however they are written |
| `cbor.zig` | `.gt => {` | `.gt => if (true) { top.pairwise = true; } else {` | deterministic form: key order, tags, depth |
| `cbor.zig` | `if (b.* == 0) return null;` | removed | an unsorted map with many keys costs a bounded amount |
| `cbor.zig` | `if (item.raw.len != bytes.len) return error.TrailingData;` | removed | deterministic form: key order, tags, depth |
| `cbor.zig` | `0, 1 => return ha.arg == hb.arg,` | `0, 1 => return false,` | repeated keys, however they are written |
| `cose.zig` | `.es256, .esp256 => try ec2(m, kty, .p256, 1),` | `.es256, .esp256 => try ec2(m, 2, .p256, 1),` | WebAuthn Level 3 section 6.5.1: the COSE_Key example |
| `cose.zig` | `if (kty != 2 or curve(m) != crv) return error.BadKey;` | `if (kty != 2 or crv == 0) return error.BadKey;` | WebAuthn Level 3 section 6.5.1: the COSE_Key example |
| `client_data.zig` | `if (sent.len < min_challenge) return false;` | removed | client data: each field |
| `client_data.zig` | `if (!sameChallenge(c.challenge, expected.challenge)) return error.ChallengeMismatch;` | removed | client data: each field |
| `client_data.zig` | `if (!contains(expected.origins, c.origin)) return error.OriginMismatch;` | removed | client data: each field |
| `client_data.zig` | `})) return error.WrongType;` | `})) {}` | client data: each field; login: each check |
| `client_data.zig` | `if (c.crossOrigin orelse false and !expected.cross_origin) return error.CrossOrigin;` | removed | crossOrigin without topOrigin |
| `client_data.zig` | `if (!expected.cross_origin or !contains(expected.top_origins, top))` | `if (!expected.cross_origin or top.len == 0)` | client data: each field |
| `client_data.zig` | `if (std.mem.startsWith(u8, json, "\xef\xbb\xbf")) json[3..] else json;` | `json;` | client data: each field |
| `registration.zig` | `if (!std.mem.eql(u8, &rp_id_hash, data.rp_id_hash)) return error.RpIdMismatch;` | removed | registration: authenticator data; login: each check |
| `registration.zig` | `if (presence and !data.flags.user_present) return error.UserNotPresent;` | `_ = presence;` | registration: authenticator data; login: each check |
| `registration.zig` | `if (verification and !data.flags.user_verified) return error.UserNotVerified;` | `_ = verification;` | registration: authenticator data; login: each check |
| `registration.zig` | `if (data.flags.backed_up and !data.flags.backup_eligible) return error.BadBackupState;` | removed | registration: authenticator data |
| `registration.zig` | `return error.AlgorithmNotOffered;` | `{}` | registration: authenticator data |
| `registration.zig` | `if (result.path.len == 0) return error.AttestationNotAccepted;` | `if (result.path.len == 0) return result;` | registration: authenticator data |
| `registration.zig` | `try x509.verifyPath(result.path.certificates(), anchors, .{ .now = options.now, .sha1 = options.attestation.sha1 });` | `_ = anchors;` | packed: certificate requirements and path; damaged input never gets through, and never panics |
| `registration.zig` | `if (!std.mem.eql(u8, id, attested.credential_id)) return error.CredentialIdMismatch;` | `if (!std.mem.eql(u8, id, attested.credential_id) and id.len == 0) return error.CredentialIdMismatch;` | registration: authenticator data |
| `authentication.zig` | `} else return error.CredentialNotAllowed;` | `}` | login: each check |
| `authentication.zig` | `if (record.id.len == 0 or !std.mem.eql(u8, record.id, response.credential_id)) return error.CredentialIdMismatch;` | removed | login: each check |
| `authentication.zig` | `.known => \|handle\| if (response.user_handle) \|h\| if (!client_data.equalSecret(h, handle)) return error.UserHandleMismatch,` | `.known => {},` | login: each check |
| `authentication.zig` | `if (data.flags.backup_eligible != record.backup_eligible) return error.BackupEligibilityChanged;` | removed | login: each check |
| `authentication.zig` | `try key.verify(response.signature, &.{ response.authenticator_data, &hash });` | `key.verify(response.signature, &.{ response.authenticator_data, &hash }) catch {};` | login: each check |
| `authentication.zig` | `data.sign_count > record.sign_count` | `data.sign_count >= record.sign_count` | login: each check |
| `authentication.zig` | `if (counter == .not_increased and !options.accept_stale_counter) return error.CounterNotIncreased;` | removed | login: each check |
| `authenticator_data.zig` | `if (rest.len != 0) return error.BadAuthenticatorData;` | removed | registration: authenticator data |
| `attestation.zig` | `.none => if (in.statement.count() == 0) .none else error.BadAttestationStatement,` | `.none => .none,` | registration: authenticator data |
| `attestation.zig` | `if (algorithm != in.key.algorithm) return error.AttestationMismatch;` | removed | packed: self attestation |
| `attestation.zig` | `try checkSignature(in.key.public, algorithm, signature, signed);` | removed | packed: certificate requirements and path; packed: self attestation; damaged input never gets through, and never panics |
| `attestation.zig` | `try checkSignature(try publicKeyOf(c), algorithm, signature, signed);` | removed | packed: certificate requirements and path |
| `attestation.zig` | `if (!c.isV3() or c.saysCa() or country.len != 2` | `if (!c.isV3() or country.len != 2` | packed: certificate requirements and path |
| `attestation.zig` | `!eql(u8, unit, "Authenticator Attestation")` | `unit.len == 0` | packed: certificate requirements and path |
| `attestation.zig` | `\|e\| if (e.critical) return error.BadAttestationCertificate;` | `\|_\| {}` | packed: certificate requirements and path |
| `attestation.zig` | `if (!eql(u8, aaguid, &data.attested.?.aaguid)) return error.AttestationMismatch;` | `if (!eql(u8, aaguid, &data.attested.?.aaguid) and aaguid.len == 0) return error.AttestationMismatch;` | packed: certificate requirements and path |
| `attestation.zig` | `if (!public.matches(in.key.public)) return error.AttestationMismatch;` | removed | tpm: certificate, structures and what they are bound to |
| `attestation.zig` | `try checkAikCertificate(c);` | removed | tpm: certificate, structures and what they are bound to |
| `attestation.zig` | `if (!c.isV3() or c.saysCa() or c.subject.len != 0) return bad;` | `if (!c.isV3() or c.saysCa()) return bad;` | tpm: certificate, structures and what they are bound to |
| `attestation.zig` | `if (c.extension("\x55\x1d\x13") == null) return bad;` | removed | tpm: certificate, structures and what they are bound to |
| `attestation.zig` | `try checkSignature(try publicKeyOf(c), algorithm, signature, &.{cert_info});` | `checkSignature(try publicKeyOf(c), algorithm, signature, &.{cert_info}) catch {};` | tpm: certificate, structures and what they are bound to |
| `attestation.zig` | `if (!bound or !public.hasName(info.name, in.options.sha1))` | `if (!bound)` | tpm: certificate, structures and what they are bound to |
| `attestation.zig` | `if (!bound or !public.hasName(info.name, in.options.sha1))` | `if ((!bound and info.name.len == 0) or !public.hasName(info.name, in.options.sha1))` | tpm: certificate, structures and what they are bound to |
| `attestation.zig` | `if (!key.eql(in.key.public)) return error.AttestationMismatch;` | removed | android-key: the key description |
| `attestation.zig` | `if (!eql(u8, description.challenge, in.client_data_hash)) return error.AttestationMismatch;` | removed | android-key: the key description |
| `attestation.zig` | `if (software.all_applications or hardware.all_applications) return error.AttestationMismatch;` | removed | android-key: the key description |
| `attestation.zig` | `if (list.origin) \|o\| if (o != 0) return error.AttestationMismatch;` | removed | android-key: the key description |
| `attestation.zig` | `if (list.purpose) \|p\| if (p != .only_sign) return error.AttestationMismatch;` | removed | android-key: the key description |
| `attestation.zig` | `const either = !in.options.android_hardware_only;` | `const either = true;` | android-key: the key description |
| `attestation.zig` | `if (path.len != 1) return error.BadAttestationStatement;` | removed | apple and fido-u2f: what they are bound to |
| `attestation.zig` | `if (!eql(u8, nonce, &h.finalResult())) return error.AttestationMismatch;` | `if (!eql(u8, nonce, &h.finalResult()) and nonce.len == 0) return error.AttestationMismatch;` | apple and fido-u2f: what they are bound to |
| `attestation.zig` | `if (!(try publicKeyOf(c)).eql(in.key.public)) return error.AttestationMismatch;` | removed | apple and fido-u2f: what they are bound to |
| `tpm.zig` | `if (try r.int(u32) != 0xff544347) return error.BadTpmStructure;` | `_ = try r.int(u32);` | tpm: certificate, structures and what they are bound to |
| `tpm.zig` | `if (try r.int(u16) != 0x8017) return error.BadTpmStructure;` | `_ = try r.int(u16);` | tpm: certificate, structures and what they are bound to |
| `tpm.zig` | `return k.curve == 0x0003 and samePoint` | `return samePoint` | tpm: certificate, structures and what they are bound to |
| `x509.zig` | `if (!std.mem.eql(u8, algorithm, try tbs.expect(der.sequence))) return error.BadDer;` | `if (!std.mem.eql(u8, algorithm, try tbs.expect(der.sequence)) and algorithm.len == 0) return error.BadDer;` | packed: certificate requirements and path |
| `x509.zig` | `if (std.mem.eql(u8, (try oneExtension(&later)).id, e.id)) return error.BadDer;` | `if (std.mem.eql(u8, (try oneExtension(&later)).id, e.id) and e.id.len == 0) return error.BadDer;` | packed: certificate requirements and path |
| `x509.zig` | `if (c.parsed.unknown_critical_extension) return error.UntrustedCertificate;` | removed | packed: certificate requirements and path |
| `x509.zig` | `or options.now > c.parsed.validity.not_after)` | `)` | packed: certificate requirements and path |
| `x509.zig` | `options.now < c.parsed.validity.not_before or` | removed | packed: certificate requirements and path |
| `x509.zig` | `if (between > max) return false;` | `if (between > max and max > 100) return false;` | certificate chains, against OpenSSL's verdict |
| `x509.zig` | `.sha1WithRSAEncryption => if (!options.sha1) return false,` | `.sha1WithRSAEncryption => {},` | certificate chains, against OpenSSL's verdict |
| `x509.zig` | `_ = issuer.publicKey() catch return false;` | removed | certificate chains, against OpenSSL's verdict |
| `x509.zig` | `c.parsed.verify(issuer.parsed, options.now) catch return false;` | removed | certificate chains, against OpenSSL's verdict; packed: certificate requirements and path; damaged input never gets through, and never panics |
| `json.zig` | `if (!std.mem.eql(u8, id_text, raw)) return error.BadResponse;` | `_ = id_text;` | JSON responses |
| `cbor.zig` | `if (options.deterministic and !options.any_float and` | `if (options.deterministic and` | deterministic form: key order, tags, depth |
| `ctaphid.zig` | `if (len != 1) return c.fail(error.BadPacket);` | removed | what a channel takes |
| `ctaphid.zig` | `if (report[4] != c.sequence) return c.fail(error.BadPacket);` | removed | what a channel takes |
| `ctaphid.zig` | `if (page != 0xf1d0 or` | `if (` | HID report descriptors |
| `pin.zig` | `if (alg.integer() != -25) return error.BadPeerKey;` | `_ = alg;` | PIN protocols, against python-fido2 |
| `pin.zig` | `secureZero(u8, &s.aes_key);` | removed | PIN protocols, against python-fido2 |
| `ctap.zig` | `if (!request.user_presence and data.flags.user_present) return error.BadResponse;` | removed | responses must answer the request |
| `ctap.zig` | `if (aaguid.len != 16) return error.BadResponse;` | removed | authenticatorGetInfo |
| `authenticator.zig` | `var stop = now >= end;` | `var stop = now >= end + 5000;` | authenticators that keep the client waiting |
| `ctaphid.zig` | `if (std.mem.readInt(u32, report[0..4], .big) != c.id) return .nothing;` | removed | what a channel takes |
| `ctaphid.zig` | `if (c.length != null and c.id != broadcast) return c.fail(error.BadPacket);` | removed | what a channel takes |
| `ctaphid.zig` | `or !std.mem.eql(u8, message[0..8], &c.nonce)) return .nothing;` | `) return .nothing;` | what a channel takes |
| `ctaphid.zig` | `if (payload.len > maxMessage(c.report_size)) return error.RequestTooLong;` | removed | messages in reports |
| `pin.zig` | `if (sent.len < over or sent.len % 16 != 0 or` | `if (sent.len < over or` | PIN protocols, against python-fido2 |
| `pin.zig` | `if (n < @max(min_length, 4))` | `if (n < min_length)` | new PINs; authenticators that keep the client waiting |
| `ctap.zig` | `if (attested.credential_id.len == 0 or !rpIs(&data, request.rp_id))` | `if (attested.credential_id.len == 0)` | responses must answer the request |
| `ctap.zig` | `} else return error.BadResponse; } var a` | `} } var a` | responses must answer the request |
| `ctap.zig` | `|n| if (info.protocol == null) {` | `|n| {` | authenticatorGetInfo |
| `ctaphid.zig` | `if (report.len != c.report_size) return c.fail(error.BadPacket);` | `if (report.len < 8) return c.fail(error.BadPacket);` | what a channel takes |
| `ctaphid.zig` | `if (len > c.buffer.len) return c.fail(error.ResponseTooLong);` | removed | what a channel takes |
| `ctaphid.zig` | `if (id == 0 or id == broadcast or` | `if (id == 0 or` | what a channel takes |
| `pin.zig` | `P256.scalar.rejectNonCanonical(private.*, .big) catch return error.BadRandom;` | removed | PIN protocols, against python-fido2 |
| `pin.zig` | `if (plain.len != 32 and !(s.protocol == .one and plain.len == 16))` | `if (plain.len != 32 and plain.len != 16)` | PIN protocols, against python-fido2 |
| `pin.zig` | `const n = std.unicode.utf8CountCodepoints(pin) catch return error.BadPin;` | `const n = pin.len;` | new PINs |
| `ctap.zig` | `if (std.mem.findScalar(cose.Algorithm, request.algorithms, algorithm) == null) return error.BadResponse;` | `_ = algorithm;` | responses must answer the request |
| `authenticator.zig` | `if (!a.channel.capabilities.cbor) return error.NotCtap2;` | removed | authenticators that keep the client waiting |
| `authenticator.zig` | `if (a.stale) try a.openChannel();` | removed | authenticators that keep the client waiting |
| `ctaphid.zig` | `if (len != 1 or c.length != null) return c.fail(error.BadPacket);` | `if (len != 1) return c.fail(error.BadPacket);` | what a channel takes |
| `ctaphid.zig` | `if (c.length == null) return .nothing;` | `if (c.length == null) return c.fail(error.BadPacket);` | what a channel takes |
| `ctaphid.zig` | `(c.id != broadcast and id != c.id)) return` | `false) return` | what a channel takes |
| `pin.zig` | `if (int(m, 1) != 2 or int(m, -1) != 1) return error.BadPeerKey;` | `if (int(m, 1) != 2) return error.BadPeerKey;` | PIN protocols, against python-fido2 |
| `pin.zig` | `Hkdf.expand(&s.aes_key, "CTAP2 AES key", prk);` | `Hkdf.expand(&s.aes_key, "CTAP2 HMAC key", prk);` | a session with CanoKey, PIN protocols one and two; PIN protocols, against python-fido2 |
| `pin.zig` | `secureZero(u8, &t.bytes);` | removed | PIN protocols, against python-fido2 |
| `ctap.zig` | `if (!rpIs(&data, request.rp_id)) return error.BadResponse;` | removed | responses must answer the request |
| `ctap.zig` | `else if (request.allow.len == 1)` | `else if (request.allow.len > 0)` | responses must answer the request |
| `authenticator.zig` | `if (bytes.len > a.info.max_message) return error.RequestTooLong;` | removed | authenticators that keep the client waiting |
| `authenticator.zig` | `return if (a.verification and !assertion.data.flags.user_verified) error.BadResponse else assertion;` | `_ = a; return assertion;` | responses must answer the request |
| `authenticator.zig` | `a.verification = with != null or request.user_verification;` | `a.verification = with != null;` | responses must answer the request |
| `authenticator.zig` | `return a.checked(try .parse(try a.command(ctap.get_next_assertion, false), &request));` | `return .parse(try a.command(ctap.get_next_assertion, false), &request);` | responses must answer the request |
| `authenticator.zig` | `if ((with != null or request.user_verification) and !created.data.flags.user_verified) return error.BadResponse;` | removed | responses must answer the request |
| `authenticator.zig` | `if ((with != null or request.user_verification) and !created` | `if (with != null and !created` | responses must answer the request |
| `pin.zig` | `.len = if (p == .one) 16 else 32 };` | `.len = if (p == .one) 32 else 32 };` | a session with CanoKey, PIN protocols one and two; PIN protocols, against python-fido2 |
| `ctap.zig` | `_ = cbor.parse(bytes, .ctap2) catch return error.BadRequest;` | removed | authenticators that keep the client waiting |
| `ctap.zig` | `else if (request.allow.len == 0) return error.BadResponse;` | removed | responses must answer the request |
| `authenticator.zig` | `try pin.check(current, 0);` | removed | authenticators that keep the client waiting |
| `authenticator.zig` | `try pin.check(text, 0);` | removed | authenticators that keep the client waiting |
| `authenticator.zig` | `errdefer a.channel.id = ctaphid.broadcast;` | removed | authenticators that keep the client waiting |
| `authenticator.zig` | `if (cancelled or !can_cancel) return error.TimedOut;` | `if (!can_cancel) return error.TimedOut;` | the tests do not end |
| `registration.zig` | `try cose.Key.parseNew(attested.public_key)` | `try cose.Key.parse(attested.public_key)` | registration: a public key with more in it, or written another way |
| `cose.zig` | `_ = cbor.parse(item.raw, .ctap2) catch return error.BadKey;` | removed | registration: a public key with more in it, or written another way |
| `cose.zig` | `return if (item.map().?.count() == parameters) key else error.BadKey;` | `return if (parameters != 0) key else error.BadKey;` | registration: a public key with more in it, or written another way |
| `authentication.zig` | `updated.sign_count = @max(data.sign_count, record.sign_count);` | `updated.sign_count = data.sign_count;` | login: each check |
