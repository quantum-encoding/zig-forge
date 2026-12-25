# Mutations

`tools/mutate.py ZIG WORKDIR` breaks one check at a time and runs the tests, which must fail. The 74 entries are in `tools/mutations.txt`; all of them turn a test red (Zig 0.17.0 with the forge's patches, x86_64 Linux, 25 December 2026). The tests are built in Debug for it, with 5 damaged copies of each vector where `zig build test` takes 1500.

Five checks had no test that noticed at first, and got one: bytes after a CBOR item, `max_depth` below the default, that a TPM's or an Android certificate's key is the credential's, the curve of a TPM key, and an unknown critical extension in a certificate that is itself an anchor.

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
