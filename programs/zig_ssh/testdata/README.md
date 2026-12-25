# Test data

`openssh/` is from openssh-portable, tag `V_10_2_P1`: `regress/unittests/sshkey/testdata/` (the keys, published test keys that guard nothing; the password of `ed25519_1_pw` is `mekmitasdigoat`) and `regress/unittests/hostkeys/testdata/known_hosts`. <https://github.com/openssh/openssh-portable>

`recordings/` holds the bytes that OpenSSH 10.6p2 (`VERSION`) sent to `tools/record.zig` on 127.0.0.1, made by `tools/record.sh`: `server.*` by sshd, `client.*` by ssh. Our side used the fixed randomness of `src/testing.zig`. OpenSSH was built from `openssh-10.6p2.tar.gz` of <https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/>.

`recordings/sftp.client` and `recordings/sftp.server` are what sftp and sftp-server of the same OpenSSH said to each other, made by `tools/record_sftp.py`.

`keygen/` was made for these tests by OpenSSH 10.6p2: `ssh-keygen -t ed25519 -a 4 -Z aes256-gcm@openssh.com -N mekmitasdigoat -C gcm`.

The vectors in `src/anchors_test.zig` are from:

| Vector | Source |
|---|---|
| mpint, name-list | RFC 4251 section 5 |
| chacha20-poly1305 | draft-ietf-sshm-chacha20-poly1305-04 appendix A |
| X25519 points of small order | <https://cr.yp.to/ecdh.html#validate> |

The cases in `src/files_test.zig` are from `regress/unittests/hostkeys/test_iterate.c` (which host has which key) and `regress/unittests/match/tests.c` (patterns) of the same tag, but for those marked otherwise.

SHA-256:

```
a95751bc4a9ac5c7ed60cb4f0fc4233c2420ea90868d393b233dac5848be3a6b  recordings/sftp.client
4d42679cc9be1758f90b5bbcbe84afaf18628646ae824ef27b458f24f9f4a5e6  recordings/sftp.server
6896947d952c0ffa9cfc676df6c666ce98e1dfe52d7d0224d9de3ea2d689bd7d  keygen/ed25519_gcm
2ae64ca3905caf49c10df7246124aa36088dcb33ab5fae1710a40468ff1c5899  keygen/ed25519_gcm.pub
74f95c1990e3512af471cf6fb58d08a8078bbab597e7ee86a7ccd233f6855fd1  openssh/ed25519_1
db4f5c8f02bfe39588574741eefad7790ca6653d764b4c4ce84d2555f1a66bb3  openssh/ed25519_1_pw
448630f4626b4dcaedc7cdc6b613b390b7185667852f0e9b24fa90ad93b0590e  openssh/ed25519_1.fp
14ca4d9b9aa53556b7fdbf52bf749236119232238a694a14b41f7d2399910271  openssh/ed25519_1.pub
31689f4706b3bdad29ee21b05af62e9f2257399d07092089944514ed5edb131d  openssh/ed25519_2
3696fe21523f2800fd11097d99b06c8eca9b7d7b74391030f874243da519de6b  openssh/ed25519_2.fp
adfcbac6351ddbcc952950faf28e67d9259b964b2e59ae9063fb514b71b28e00  openssh/ed25519_2.pub
98cf1fa8126d38df78f85fdde6feddc3014d3a79e73418b0abae5722cdeb9d58  openssh/known_hosts
d63d3106311a68bbc4127300c9c8bc9bc513e00825ad24fb1a50175d23a92869  recordings/client.curve25519-sha256.aes256-gcm
214db45a3a0224203415422fee1c3b930c92bd4dd41255e41ca64f7423743753  recordings/client.curve25519-sha256.chacha20-poly1305
836818fd1d031ab7a9979632365f68fb6cb427bac7be1c0ca041fe8c32ae7523  recordings/client.mlkem768x25519-sha256.aes256-gcm
c6e1c64e0d7b493eb8f6bc33e937966f41c970f3dd56bf66f64fdfc48f80a678  recordings/client.mlkem768x25519-sha256.chacha20-poly1305
cd70af7b152759c0269fa1850284d78a15cf929a929783886caf66a80757ebc9  recordings/host.pub
a7ee4928959f9a59960e90013673ac00ec086256efb8f0fc109c14ec48587759  recordings/server.curve25519-sha256.aes256-gcm
059e0f5da45521c2f07a898db2e7a5f90bb9f135d9c1ada2281d9992fbe020f2  recordings/server.curve25519-sha256.chacha20-poly1305
8ace6fa038b05486d1c18301b96e1543546017224b0eb71bebb62a57929affc6  recordings/server.mlkem768x25519-sha256.aes256-gcm
c03afb48522dd0165dbcec14acc19d4dbe100c1e1a7b0bfd5299d2d13a74f57c  recordings/server.mlkem768x25519-sha256.chacha20-poly1305
d981fb93ca030c7df68cc56254cf88f25e915e7d0c50a54612459ba62488ea4b  recordings/VERSION
```
