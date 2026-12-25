//! Test keys that were published to be used as test keys: everyone has them, so they protect
//! nothing. Never serve anything real with them.
//!
//! - ed25519*: RFC 8410 section 10.3, https://www.rfc-editor.org/rfc/rfc8410.txt
//!   sha256 90a0ff0b3dd661d3e26e1873f40f2ca8b41709a7bbd755a1ed3599c4746313d2
//! - p256_sec1, p384_sec1, and the key in rsa: RFC 9500 sections 2.3 and 2.1,
//!   https://www.rfc-editor.org/rfc/rfc9500.txt
//!   sha256 838d15624be54dc05b5b803d1b7e117f3e15ad34337e83c1b24e9ce7bf0f2a1a
//! - rsa and p256_pkcs8 (as PKCS#8), ed25519_encrypted and the self-signed certificates: made
//!   from those keys with OpenSSL 4.1.1 (`openssl pkcs8 -topk8`, `openssl req -x509 -days 36500`).
//!
//! Copyright (c) IETF Trust and the persons identified as the documents' authors; Code
//! Components under the Simplified BSD License.

pub const ed25519 =
    \\-----BEGIN PRIVATE KEY-----
    \\MC4CAQAwBQYDK2VwBCIEINTuctv5E1hK1bbY8fdp+K06/nwoy/HU++CXqI9EdVhC
    \\-----END PRIVATE KEY-----
;

pub const ed25519_v2 =
    \\-----BEGIN PRIVATE KEY-----
    \\MHICAQEwBQYDK2VwBCIEINTuctv5E1hK1bbY8fdp+K06/nwoy/HU++CXqI9EdVhC
    \\oB8wHQYKKoZIhvcNAQkJFDEPDA1DdXJkbGUgQ2hhaXJzgSEAGb9ECWmEzf6FQbrB
    \\Z9w7lshQhqowtrbLDFw4rXAxZuE=
    \\-----END PRIVATE KEY-----
;

pub const ed25519_encrypted =
    \\-----BEGIN ENCRYPTED PRIVATE KEY-----
    \\MIGjMF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBCC/qC00cYT96DpOrie
    \\OF6mAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQU/5BpdpDAbCAdjEv
    \\egLL9QRAP0O78OIlgY/ssHSKX5yZfi6OAJuU3Nm1oj+0CFxjfs+yD1ASFxxOVKG9
    \\1C/9EUjAX0hHtdvL9S5B+k2DUwuj/Q==
    \\-----END ENCRYPTED PRIVATE KEY-----
;

pub const p256_sec1 =
    \\-----BEGIN EC PRIVATE KEY-----
    \\MHcCAQEEIObLW92AqkWunJXowVR2Z5/+yVPBaFHnEedDk5WJxk/BoAoGCCqGSM49
    \\AwEHoUQDQgAEQiVI+I+3gv+17KN0RFLHKh5Vj71vc75eSOkyMsxFxbFsTNEMTLjV
    \\uKFxOelIgsiZJXKZNCX0FBmrfpCkKklCcg==
    \\-----END EC PRIVATE KEY-----
;

pub const p256_pkcs8 =
    \\-----BEGIN PRIVATE KEY-----
    \\MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg5stb3YCqRa6clejB
    \\VHZnn/7JU8FoUecR50OTlYnGT8GhRANCAARCJUj4j7eC/7Xso3REUscqHlWPvW9z
    \\vl5I6TIyzEXFsWxM0QxMuNW4oXE56UiCyJklcpk0JfQUGat+kKQqSUJy
    \\-----END PRIVATE KEY-----
;

pub const p384_sec1 =
    \\-----BEGIN EC PRIVATE KEY-----
    \\MIGkAgEBBDDiVjMo36v2gYhga5EyQoHB1YpEVkMbCdUQs1/syfMHyhgihG+iZxNx
    \\qagbrA41dJ2gBwYFK4EEACKhZANiAARbCQG4hSMpbrkZ1Q/6GpyzdLxNQJWGKCv+
    \\yhGx2VrbtUc0r1cL+CtyKM8ia89MJd28/jsaOtOUMO/3Y+HWjS4VHZFyC3eVtY2m
    \\s0Y5YTqPubWo2kjGdHEX+ZGehCTzfsg=
    \\-----END EC PRIVATE KEY-----
;

pub const rsa =
    \\-----BEGIN PRIVATE KEY-----
    \\MIICdwIBADANBgkqhkiG9w0BAQEFAASCAmEwggJdAgEAAoGBALDRg1Koj1PVUW9G
    \\wg56Nn196IrPVKAZ9t71erm0TO3bIkKxvKD7G1y4KzA2F2pjkDVk3sbrQdsvj8eH
    \\9OUuEUnjM0dXKXP2YMPHfKngghwraVvnrp19MPQHkRD0iq5vi3AtR0spAIF/KGYk
    \\m+wSorGbgnhBaAj4GuH8+bd3imI/AgMBAAECgYBILp+PpOQt8w11gctCob2Q6U9/
    \\Kzh+y1qulkPtf59QEn8f/vLkPN5ksYJgAhT5B4Ada/pN9khCNF5btDLTREUl2DAW
    \\VMVEKwpeEbnH4gH6MvQauvTwpuA88ODLgmbGKtEdlW1TyUZuSJlf6iYMhTbwQcs1
    \\YvqsURxNZqj+0RGykQJBAOnYbk3DSphafsdab1SnXORROeRSQLOGq3Edt5G82YcY
    \\oTuvIYwkSTZGaAdWy1Cmy+4VjiUhRJkSMBwNQUkRGEUCQQDBkfo7VQs5GnywcoN2
    \\J3KV5hxlTwvvL1jc5clioQt9118GAVRl5VB25GYmPuvK7SDS66s5MT6LxWcyD+iy
    \\3GKzAkEA5zrgN3y4slYprq66D5c+v3WiLSc4W0z7Ees0raNz5aZxKDdQkOcAje6o
    \\xzkH6kREurQNzqFK16GoeNSSjdGdkQJAQZl5FhZyIT4Kt7l3N9mSiZ5cTTEGuF5x
    \\XRs6roQpYtJUT7KvqYCXTlOFEr0MJ89I6nIXquA3dCLIID0n/UWW5QJBALmdf49N
    \\TUVfH7pGLZkKLoSMQowevuAdwAGEyKdlg603n2mtr1R1VDD2PEJT0bt4zJvSMmQ0
    \\AIC4TBqRfeCLbts=
    \\-----END PRIVATE KEY-----
;

pub const ed25519_cert =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBUTCCAQOgAwIBAgIUEKRfF+6asvGYYtkvai0IxBlMm20wBQYDK2VwMBoxGDAW
    \\BgNVBAMMD2VkLmV4YW1wbGUudGVzdDAgFw0yNjEyMjUwNzI5MzBaGA8yMTI2MTIw
    \\MTA3MjkzMFowGjEYMBYGA1UEAwwPZWQuZXhhbXBsZS50ZXN0MCowBQYDK2VwAyEA
    \\Gb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuGjWTBXMB0GA1UdDgQWBBSi
    \\jMH4bllg0+A651yWLJeo1EgpPDAPBgNVHRMBAf8EBTADAQH/MCUGA1UdEQQeMByC
    \\D2VkLmV4YW1wbGUudGVzdIIJbG9jYWxob3N0MAUGAytlcANBAIFsTiaw4OV2Y2l4
    \\2ODs1BLgjX6Rzi2aBD4p7Z4h54BAR/bGTd9GeUXLPixZKzPn/LMne+U50Hjt/AmA
    \\kmRWFwc=
    \\-----END CERTIFICATE-----
;

pub const p256_cert =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBmjCCAUGgAwIBAgIUeoBuCVNMy7nBuZLi34torNC8gFYwCgYIKoZIzj0EAwIw
    \\GjEYMBYGA1UEAwwPZWMuZXhhbXBsZS50ZXN0MCAXDTI2MTIyNTA3MjkzMVoYDzIx
    \\MjYxMjAxMDcyOTMxWjAaMRgwFgYDVQQDDA9lYy5leGFtcGxlLnRlc3QwWTATBgcq
    \\hkjOPQIBBggqhkjOPQMBBwNCAARCJUj4j7eC/7Xso3REUscqHlWPvW9zvl5I6TIy
    \\zEXFsWxM0QxMuNW4oXE56UiCyJklcpk0JfQUGat+kKQqSUJyo2MwYTAdBgNVHQ4E
    \\FgQUW3CnmBf3n/Y30vfj3ERsIQnXu9QwDwYDVR0TAQH/BAUwAwEB/zAvBgNVHREE
    \\KDAmgg9lYy5leGFtcGxlLnRlc3SCEyoud2lsZC5leGFtcGxlLnRlc3QwCgYIKoZI
    \\zj0EAwIDRwAwRAIgc8mYS16d+Xh160/omuI0SzLC4OgjOXXK9GW1yn2n9qUCIBbZ
    \\5gcnfB942K/6F5QeKIs4/Oh1eAmOCdsJoYOtibDx
    \\-----END CERTIFICATE-----
;
