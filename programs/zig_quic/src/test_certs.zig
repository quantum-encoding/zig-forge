//! Certificates for tests and local interop, and the key of the leaf. The keys were published
//! as test keys in RFC 9500 (sections 2.3 and 2.4), so everyone has them and they protect
//! nothing. Never serve anything real with them.
//!
//! root: self-signed by the P-384 key; leaf: for localhost, quic.test, 127.0.0.1 and ::1, the
//! P-256 key. Made with OpenSSL 4.1.1 (`openssl req -x509`, `openssl x509 -req -days 36500`).

pub const root =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBvTCCAUOgAwIBAgIUGPrxZyyhxevon4ZswgYbAAWW28EwCgYIKoZIzj0EAwMw
    \\HTEbMBkGA1UEAwwSemlnX3F1aWMgdGVzdCByb290MCAXDTI2MTIyNTA3Mzk0OFoY
    \\DzIxMjYxMjAxMDczOTQ4WjAdMRswGQYDVQQDDBJ6aWdfcXVpYyB0ZXN0IHJvb3Qw
    \\djAQBgcqhkjOPQIBBgUrgQQAIgNiAARbCQG4hSMpbrkZ1Q/6GpyzdLxNQJWGKCv+
    \\yhGx2VrbtUc0r1cL+CtyKM8ia89MJd28/jsaOtOUMO/3Y+HWjS4VHZFyC3eVtY2m
    \\s0Y5YTqPubWo2kjGdHEX+ZGehCTzfsijQjBAMB0GA1UdDgQWBBQK46D+ndQldpi1
    \\63Lrygznvz318TAPBgNVHRMBAf8EBTADAQH/MA4GA1UdDwEB/wQEAwIBBjAKBggq
    \\hkjOPQQDAwNoADBlAjEAlARuEtF9svha8dSlPS/CD5UDlAF+IiFm1CnNtAs/UgbA
    \\c2Wr7ki+mP2xupHf64xoAjAhPqH0W25bYnrSdNw/x1p0NprCQIDipDp1+uQrDZU+
    \\1CTvbbXOJohrW8qX6JsmLG0=
    \\-----END CERTIFICATE-----
;

pub const leaf =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBwzCCAUmgAwIBAgIUVemnT3XSQvUHQT6qjeXANHGNIJAwCgYIKoZIzj0EAwMw
    \\HTEbMBkGA1UEAwwSemlnX3F1aWMgdGVzdCByb290MCAXDTI2MTIyNTA3Mzk0OFoY
    \\DzIxMjYxMjAxMDczOTQ4WjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwWTATBgcqhkjO
    \\PQIBBggqhkjOPQMBBwNCAARCJUj4j7eC/7Xso3REUscqHlWPvW9zvl5I6TIyzEXF
    \\sWxM0QxMuNW4oXE56UiCyJklcpk0JfQUGat+kKQqSUJyo24wbDA3BgNVHREEMDAu
    \\gglsb2NhbGhvc3SCCXF1aWMudGVzdIcEfwAAAYcQAAAAAAAAAAAAAAAAAAAAATAM
    \\BgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDATBgNVHSUEDDAKBggrBgEFBQcD
    \\ATAKBggqhkjOPQQDAwNoADBlAjEA8RAjWugnBhEqjq5z1YLJkQeJpxtXY8CJuNu/
    \\J23Gf8or5KMKs+rvdvj+AK0iZOLlAjBijSfbW5WVM0USIbyIalro+jArAwnp+BMR
    \\VC1j55+Kl9mZ/21g9T1zw2hVj1+lJkE=
    \\-----END CERTIFICATE-----
;

/// RFC 9500 section 2.3.
pub const leaf_key =
    \\-----BEGIN EC PRIVATE KEY-----
    \\MHcCAQEEIObLW92AqkWunJXowVR2Z5/+yVPBaFHnEedDk5WJxk/BoAoGCCqGSM49
    \\AwEHoUQDQgAEQiVI+I+3gv+17KN0RFLHKh5Vj71vc75eSOkyMsxFxbFsTNEMTLjV
    \\uKFxOelIgsiZJXKZNCX0FBmrfpCkKklCcg==
    \\-----END EC PRIVATE KEY-----
;
