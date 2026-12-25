//! Certificates for tests and local interop, and the key of the leaf. The keys were published
//! as test keys in RFC 9500 (section 2.3), so everyone has them and they protect
//! nothing. Never serve anything real with them.
//!
//! Interop uses `root` and `leaf`; the virtual-network tests use the `quick` ones, which are
//! cheap to verify without optimisation: P-256 root, Ed25519 leaf with the key RFC 8410
//! section 10.3 publishes.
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

pub const quick_root =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBgjCCASigAwIBAgIUWyMFtRDdrtK/qBkxUk3fcPOmjTcwCgYIKoZIzj0EAwIw
    \\HjEcMBoGA1UEAwwTemlnX3F1aWMgcXVpY2sgcm9vdDAgFw0yNjEyMjUwNzU5NTla
    \\GA8yMTI2MTIwMTA3NTk1OVowHjEcMBoGA1UEAwwTemlnX3F1aWMgcXVpY2sgcm9v
    \\dDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABEIlSPiPt4L/teyjdERSxyoeVY+9
    \\b3O+XkjpMjLMRcWxbEzRDEy41bihcTnpSILImSVymTQl9BQZq36QpCpJQnKjQjBA
    \\MB0GA1UdDgQWBBRbcKeYF/ef9jfS9+PcRGwhCde71DAPBgNVHRMBAf8EBTADAQH/
    \\MA4GA1UdDwEB/wQEAwIBBjAKBggqhkjOPQQDAgNIADBFAiBffj6J6PqS4dYRCsjk
    \\cTGY47/uvdp5YarJiVMQcCU76wIhAMmWbSO2f1PsL1j+wwJBS7SiIImDRRuV6kc5
    \\/fCTNIRF
    \\-----END CERTIFICATE-----
;

pub const quick_leaf =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBdjCCARugAwIBAgIUHc/FzE9FwR7AsjoDIDi3+nFcpzEwCgYIKoZIzj0EAwIw
    \\HjEcMBoGA1UEAwwTemlnX3F1aWMgcXVpY2sgcm9vdDAgFw0yNjEyMjUwNzU5NTla
    \\GA8yMTI2MTIwMTA3NTk1OVowFDESMBAGA1UEAwwJbG9jYWxob3N0MCowBQYDK2Vw
    \\AyEAGb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuGjbjBsMDcGA1UdEQQw
    \\MC6CCWxvY2FsaG9zdIIJcXVpYy50ZXN0hwR/AAABhxAAAAAAAAAAAAAAAAAAAAAB
    \\MAwGA1UdEwEB/wQCMAAwDgYDVR0PAQH/BAQDAgeAMBMGA1UdJQQMMAoGCCsGAQUF
    \\BwMBMAoGCCqGSM49BAMCA0kAMEYCIQCfo6fBNgTQOhVuCtbudaTfA+geDyfWkHFR
    \\vOUl20vzdQIhAOv1pY3gdJqTbfsXSKGmIy8jYrSfocNxVa4YK6ShIPZB
    \\-----END CERTIFICATE-----
;

/// RFC 8410 section 10.3.
pub const quick_leaf_key =
    \\-----BEGIN PRIVATE KEY-----
    \\MC4CAQAwBQYDK2VwBCIEINTuctv5E1hK1bbY8fdp+K06/nwoy/HU++CXqI9EdVhC
    \\-----END PRIVATE KEY-----
;
