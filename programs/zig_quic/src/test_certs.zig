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

/// Like `quick_leaf`, but signed by "zig_quic inter". The certificates below are the issuers a
/// test can put behind it; all have the key of `quick_root`.
pub const inter_leaf =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBlTCCATygAwIBAgIQTgWbRYc9hLQZ/LqlU9KjPzAKBggqhkjOPQQDAjAZMRcw
    \\FQYDVQQDDA56aWdfcXVpYyBpbnRlcjAgFw0yNjEyMjUxMDIzMDZaGA8yMTI2MTIw
    \\MTEwMjMwNlowFDESMBAGA1UEAwwJbG9jYWxob3N0MCowBQYDK2VwAyEAGb9ECWmE
    \\zf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuGjgZcwgZQwHwYDVR0RBBgwFoIJbG9j
    \\YWxob3N0gglxdWljLnRlc3QwDAYDVR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMCB4Aw
    \\EwYDVR0lBAwwCgYIKwYBBQUHAwEwHQYDVR0OBBYEFKKMwfhuWWDT4DrnXJYsl6jU
    \\SCk8MB8GA1UdIwQYMBaAFFtwp5gX95/2N9L349xEbCEJ17vUMAoGCCqGSM49BAMC
    \\A0cAMEQCIGLmn98Gux8S3UfPQvxlDRq5Z5J8F8+CGVRaFDkNqy13AiAaW0kf+Wwl
    \\cZRC7PhgzML+XrJBOYmOHctttgKq0iyYew==
    \\-----END CERTIFICATE-----
;

/// May sign certificates.
pub const inter =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBeTCCAR+gAwIBAgIQSWVsfcx8bbYUmqfTKN/C3zAKBggqhkjOPQQDAjAeMRww
    \\GgYDVQQDDBN6aWdfcXVpYyBxdWljayByb290MCAXDTI2MTIyNTEwMjMwNloYDzIx
    \\MjYxMjAxMTAyMzA2WjAZMRcwFQYDVQQDDA56aWdfcXVpYyBpbnRlcjBZMBMGByqG
    \\SM49AgEGCCqGSM49AwEHA0IABEIlSPiPt4L/teyjdERSxyoeVY+9b3O+XkjpMjLM
    \\RcWxbEzRDEy41bihcTnpSILImSVymTQl9BQZq36QpCpJQnKjQjBAMA8GA1UdEwEB
    \\/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMB0GA1UdDgQWBBRbcKeYF/ef9jfS9+Pc
    \\RGwhCde71DAKBggqhkjOPQQDAgNIADBFAiEAyrfpsOZ+buRkBjc0JCjL1ZsDQNS2
    \\k4gpmZLn4ExhJW8CIEP2AeBSbominDFLAaTrVuGn4yWnnS+vO0D/SS4ELv7g
    \\-----END CERTIFICATE-----
;

/// CA:FALSE.
pub const inter_not_ca =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBdzCCARygAwIBAgIQSglyizA4zZeRn562QRi4zzAKBggqhkjOPQQDAjAeMRww
    \\GgYDVQQDDBN6aWdfcXVpYyBxdWljayByb290MCAXDTI2MTIyNTEwMjMwNloYDzIx
    \\MjYxMjAxMTAyMzA2WjAZMRcwFQYDVQQDDA56aWdfcXVpYyBpbnRlcjBZMBMGByqG
    \\SM49AgEGCCqGSM49AwEHA0IABEIlSPiPt4L/teyjdERSxyoeVY+9b3O+XkjpMjLM
    \\RcWxbEzRDEy41bihcTnpSILImSVymTQl9BQZq36QpCpJQnKjPzA9MAwGA1UdEwEB
    \\/wQCMAAwDgYDVR0PAQH/BAQDAgEGMB0GA1UdDgQWBBRbcKeYF/ef9jfS9+PcRGwh
    \\Cde71DAKBggqhkjOPQQDAgNJADBGAiEAxBCR2N4/5hq/KD2Q7UPT43UOKblBtx+6
    \\FK/Z4j0s0LQCIQC/J5tO/mwggf2oPIxPgBvgZ1+IlwQJzsv0aM/nOVlWMQ==
    \\-----END CERTIFICATE-----
;

/// CA:TRUE, but its key usage has no keyCertSign.
pub const inter_no_sign =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBejCCAR+gAwIBAgIQSRm36ZdKVB/zYiCd8cF53DAKBggqhkjOPQQDAjAeMRww
    \\GgYDVQQDDBN6aWdfcXVpYyBxdWljayByb290MCAXDTI2MTIyNTEwMjMwNloYDzIx
    \\MjYxMjAxMTAyMzA2WjAZMRcwFQYDVQQDDA56aWdfcXVpYyBpbnRlcjBZMBMGByqG
    \\SM49AgEGCCqGSM49AwEHA0IABEIlSPiPt4L/teyjdERSxyoeVY+9b3O+XkjpMjLM
    \\RcWxbEzRDEy41bihcTnpSILImSVymTQl9BQZq36QpCpJQnKjQjBAMA8GA1UdEwEB
    \\/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgGCMB0GA1UdDgQWBBRbcKeYF/ef9jfS9+Pc
    \\RGwhCde71DAKBggqhkjOPQQDAgNJADBGAiEA0nMWTazdZ5G988M9B3I9jMcxgtqI
    \\6gl5WEoZqmBoZcYCIQCM9VCmOfWDAiJ8GFnoE88tkDqIA9T3lyf7izZ3M/UYow==
    \\-----END CERTIFICATE-----
;

/// May sign, and is itself signed by "zig_quic upper".
pub const inter_of_upper =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBczCCARqgAwIBAgIQTQygv4se0is+JCFlVqjNpjAKBggqhkjOPQQDAjAZMRcw
    \\FQYDVQQDDA56aWdfcXVpYyB1cHBlcjAgFw0yNjEyMjUxMDIzMDZaGA8yMTI2MTIw
    \\MTEwMjMwNlowGTEXMBUGA1UEAwwOemlnX3F1aWMgaW50ZXIwWTATBgcqhkjOPQIB
    \\BggqhkjOPQMBBwNCAARCJUj4j7eC/7Xso3REUscqHlWPvW9zvl5I6TIyzEXFsWxM
    \\0QxMuNW4oXE56UiCyJklcpk0JfQUGat+kKQqSUJyo0IwQDAPBgNVHRMBAf8EBTAD
    \\AQH/MA4GA1UdDwEB/wQEAwIBBjAdBgNVHQ4EFgQUW3CnmBf3n/Y30vfj3ERsIQnX
    \\u9QwCgYIKoZIzj0EAwIDRwAwRAIgUDwjgmnbSpRUF4jq1CMQ0akSmKPOJKFcpC0f
    \\HG4bvw8CIFd1K2o4KAOAmp3/IYfrJ494g+8o+GN5fCOG2xWwud/6
    \\-----END CERTIFICATE-----
;

/// pathlen:0, so nothing it signs may be a CA in the chain.
pub const upper_0 =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBfDCCASKgAwIBAgIQRIRsaXaRhghoZWdww/EgmTAKBggqhkjOPQQDAjAeMRww
    \\GgYDVQQDDBN6aWdfcXVpYyBxdWljayByb290MCAXDTI2MTIyNTEwMjMwNloYDzIx
    \\MjYxMjAxMTAyMzA2WjAZMRcwFQYDVQQDDA56aWdfcXVpYyB1cHBlcjBZMBMGByqG
    \\SM49AgEGCCqGSM49AwEHA0IABEIlSPiPt4L/teyjdERSxyoeVY+9b3O+XkjpMjLM
    \\RcWxbEzRDEy41bihcTnpSILImSVymTQl9BQZq36QpCpJQnKjRTBDMBIGA1UdEwEB
    \\/wQIMAYBAf8CAQAwDgYDVR0PAQH/BAQDAgEGMB0GA1UdDgQWBBRbcKeYF/ef9jfS
    \\9+PcRGwhCde71DAKBggqhkjOPQQDAgNIADBFAiEAhyXRDsBM6K0F3/JXKYZNUP+/
    \\eU2LEI7plPhe5fGFnQcCIF39ACdrA/w3ProQLLOw6DQ0C+29Bl9zTDdeE4zlyW+Z
    \\-----END CERTIFICATE-----
;

/// pathlen:1.
pub const upper_1 =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBezCCASKgAwIBAgIQQrLQcoWE410wMOAGN2wQMzAKBggqhkjOPQQDAjAeMRww
    \\GgYDVQQDDBN6aWdfcXVpYyBxdWljayByb290MCAXDTI2MTIyNTEwMjMwNloYDzIx
    \\MjYxMjAxMTAyMzA2WjAZMRcwFQYDVQQDDA56aWdfcXVpYyB1cHBlcjBZMBMGByqG
    \\SM49AgEGCCqGSM49AwEHA0IABEIlSPiPt4L/teyjdERSxyoeVY+9b3O+XkjpMjLM
    \\RcWxbEzRDEy41bihcTnpSILImSVymTQl9BQZq36QpCpJQnKjRTBDMBIGA1UdEwEB
    \\/wQIMAYBAf8CAQEwDgYDVR0PAQH/BAQDAgEGMB0GA1UdDgQWBBRbcKeYF/ef9jfS
    \\9+PcRGwhCde71DAKBggqhkjOPQQDAgNHADBEAiBYWy/ZqeJmnrnMm8t3z08p4loD
    \\09PZSEXgFnHnogUePAIgDS4ZDCTkrZf5jdMGDEksdjdnA1hIHgPj9iC86zz2zUU=
    \\-----END CERTIFICATE-----
;

/// RFC 8410 section 10.3.
pub const quick_leaf_key =
    \\-----BEGIN PRIVATE KEY-----
    \\MC4CAQAwBQYDK2VwBCIEINTuctv5E1hK1bbY8fdp+K06/nwoy/HU++CXqI9EdVhC
    \\-----END PRIVATE KEY-----
;
