# Mutations

Each row breaks one check in the source; `red` means that the named tests then fail. Made by `tools/mutate.py` from `tools/mutations.json`, whose entries have the exact edits.

| File | Broken | Tests | Result |
|---|---|---|---|
| `src/wire.zig` | mpint keeps leading zeros | anchors | red |
| `src/wire.zig` | mpint without the sign byte | anchors | red |
| `src/wire.zig` | empty names in a name-list | anchors | red |
| `src/wire.zig` | name-list may end in a comma | anchors | red |
| `src/wire.zig` | control characters in names | anchors | red |
| `src/wire.zig` | trailing bytes accepted | hostile | red |
| `src/cipher.zig` | chacha20 payload starts at block 0 | anchors | red |
| `src/cipher.zig` | chacha20 keys swapped | anchors | red |
| `src/cipher.zig` | sequence number little-endian | anchors | red |
| `src/cipher.zig` | chacha20 tag not checked | anchors, transport | red |
| `src/cipher.zig` | GCM tag not checked | transport | red |
| `src/cipher.zig` | GCM nonce does not advance | recordings | red |
| `src/cipher.zig` | GCM counter in the wrong bytes | recordings | red |
| `src/kex.zig` | hybrid secrets in the wrong order | recordings | red |
| `src/kex.zig` | hybrid secret as an mpint | recordings | red |
| `src/kex.zig` | an exchange with any host key has a hash | transport | red |
| `src/transport.zig` | the host key's holder is given the hash alone | transport | red |
| `src/kex.zig` | point of small order accepted | anchors | red |
| `src/kex.zig` | client value of the wrong length | hostile | red |
| `src/kex.zig` | exchange hash leaves out a KEXINIT | recordings | red |
| `src/kex.zig` | second key block without the first | recordings | red |
| `src/kex.zig` | key letter ignored | recordings | red |
| `src/keys.zig` | signature not checked | recordings, hostile | red |
| `src/transport.zig` | strict: messages of other layers in the exchange | hostile | red |
| `src/transport.zig` | strict: something before KEXINIT | hostile | red |
| `src/transport.zig` | strict: send sequence not reset | recordings, transport | red |
| `src/transport.zig` | strict: receive sequence not reset | recordings, transport | red |
| `src/transport.zig` | strict: our own names count for the peer's | hostile | red |
| `src/transport.zig` | chacha20 without strict key exchange | hostile | red |
| `src/transport.zig` | wrong guess not skipped | hostile | red |
| `src/transport.zig` | right guess skipped | hostile | red |
| `src/transport.zig` | compression not negotiated | hostile | red |
| `src/transport.zig` | host key algorithm not negotiated | hostile | red |
| `src/transport.zig` | server's order decides | transport | red |
| `src/transport.zig` | NEWKEYS at any time | hostile | red |
| `src/transport.zig` | KEXINIT twice | hostile | red |
| `src/transport.zig` | keys renewed before there is a user | hostile, transport | red |
| `src/transport.zig` | upper layers during the exchange | hostile | red |
| `src/transport.zig` | EXT_INFO at any time | hostile | red |
| `src/transport.zig` | host key may change | hostile | red |
| `src/transport.zig` | host key signature not looked at | recordings, hostile | red |
| `src/transport.zig` | no wait for the word on the host key | transport | red |
| `src/transport.zig` | no limit on a packet's length | hostile | red |
| `src/transport.zig` | length not in whole blocks | hostile | red |
| `src/transport.zig` | padding too short | hostile | red |
| `src/transport.zig` | padding longer than the packet | hostile | red |
| `src/transport.zig` | no limit on output | hostile | red |
| `src/transport.zig` | no limit on packets under one key | hostile | red |
| `src/transport.zig` | keys not renewed by bytes | transport | red |
| `src/transport.zig` | keys not renewed by packets | transport | red |
| `src/transport.zig` | messages do not wait for new keys | transport | red |
| `src/transport.zig` | a session id for each exchange | transport | red |
| `src/transport.zig` | a client may say 1.99 | hostile | red |
| `src/transport.zig` | control characters in the version | hostile | red |
| `src/transport.zig` | no limit on lines before the version | hostile | red |
| `src/transport.zig` | no limit on the length of a line | hostile | red |
| `src/client.zig` | success without having asked | login | red |
| `src/client.zig` | signs with a key that was not offered | login | red |
| `src/client.zig` | any algorithm for the offered key | login | red |
| `src/client.zig` | session id not signed | login | red |
| `src/client.zig` | no limit on questions | login | red |
| `src/client.zig` | the number of answers may be wrong | login | red |
| `src/client.zig` | two requests at once | login | red |
| `src/client.zig` | any message once open | login | red |
| `src/transport.zig` | a password shows its length | login | red |
| `src/channels.zig` | more than the window is sent | login | red |
| `src/channels.zig` | longer than the peer's packets | login | red |
| `src/channels.zig` | window overflow | login | red |
| `src/channels.zig` | more data than our window | login | red |
| `src/channels.zig` | more data than a message may hold | login | red |
| `src/channels.zig` | data after the end | login | red |
| `src/channels.zig` | opened twice | login | red |
| `src/channels.zig` | answers to nothing | login | red |
| `src/channels.zig` | global answers to nothing | login | red |
| `src/channels.zig` | answers in the wrong order | login | red |
| `src/channels.zig` | the server may open channels | login | red |
| `src/channels.zig` | close not answered | login | red |
| `src/key_file.zig` | no limit on bcrypt's rounds | files | red (does not end) |
| `src/key_file.zig` | GCM tag of a key file not checked | files | red |
| `src/key_file.zig` | check numbers not compared | files | red |
| `src/key_file.zig` | padding of a key file not checked | files | red |
| `src/key_file.zig` | public key in the clear not compared | files | red |
| `src/key_file.zig` | public key in the private part not compared | files | red |
| `src/key_file.zig` | public key behind the seed not compared | files | red |
| `src/known_hosts.zig` | revoked keys accepted | files | red |
| `src/known_hosts.zig` | a changed key is an unknown one | files | red |
| `src/known_hosts.zig` | exceptions ignored | files | red |
| `src/known_hosts.zig` | hashed names not found | files | red |
| `src/text.zig` | no way back to the last star | files | red |
| `src/known_hosts.zig` | names that are patterns written | files | red |
| `src/known_hosts.zig` | the port not part of the name | files | red |
| `src/agent.zig` | the agent's signature not checked | files | red |
| `src/agent.zig` | no limit on the agent's answer | files | red |
| `src/text.zig` | control characters shown | files | red |
| `src/text.zig` | directions of writing shown | files | red |
| `src/cli/login.zig` | a changed host key goes on | interop:host_keys | red |
| `src/cli/login.zig` | a revoked host key goes on | interop:host_keys | red |
| `src/cli/login.zig` | an unknown host key without a question | interop:host_keys | red |
| `src/cli/login.zig` | any answer is a yes | interop:host_keys | red |
| `src/cli/login.zig` | passwords echoed | interop:asyncssh_password | red |
| `src/cli/login.zig` | banner not filtered | interop:asyncssh_password | red |
| `src/server.zig` | signature not checked | server | red |
| `src/server.zig` | session id not in what is signed | server | red |
| `src/server.zig` | a yes to an offer logs in | server | red |
| `src/server.zig` | failures not counted | server | red |
| `src/server.zig` | offers not counted | server | red |
| `src/server.zig` | the user may change | server | red |
| `src/server.zig` | any service | server | red |
| `src/server.zig` | passwords where there are none | server | red |
| `src/server.zig` | a change of password counts as a password | server | red |
| `src/server.zig` | channels before the login | server | red |
| `src/server.zig` | requests after the login break the connection | server | red |
| `src/channels.zig` | no limit on sessions | server | red |
| `src/channels.zig` | any type of channel | server | red |
| `src/channels.zig` | an exit status from the client | server | red |
| `src/channels.zig` | data after our close is given out | server | red |
| `src/channels.zig` | more given back than was received | server | red |
| `src/cli/login.zig` | --accept-new for a host known by other keys | interop:host_keys | red |
| `src/sftp.zig` | the draft's order for symlinks | sftp | red |
| `src/sftp.zig` | a path is a name | sftp, interop:a_server_that | red |
| `src/sftp.zig` | the directory above is a name | sftp | red |
| `src/sftp.zig` | no limit on a message | sftp | red |
| `src/sftp.zig` | answers to nothing | sftp | red |
| `src/sftp.zig` | an answer counts twice | sftp | red |
| `src/sftp.zig` | no limit on a handle | sftp | red |
| `src/sftp.zig` | any version | sftp | red |
| `src/sftp.zig` | unknown attributes accepted | sftp | red |
| `src/sftp.zig` | names not read before they are given out | sftp | red |
| `src/cli/remote.zig` | paths for names written | interop:a_server_that | red |
| `src/cli/remote.zig` | more data than was asked for | interop:a_server_that | red |
| `src/cli/remote.zig` | files not cut to their new length | interop:zscp | red |
| `src/cli/zsftp-server.zig` | handles that were closed | interop:raw_server | red |
| `src/cli/zsftp-server.zig` | rename replaces a file | interop:raw_server | red |
| `src/known_hosts.zig` | the length of a decoded salt is not looked at | files | red |
| `src/transport.zig` | as much output waits before the login as after | hostile | red |
| `src/cli/login.zig` | a question of the server is not marked as its own | interop:asyncssh_interactive | red |
| `src/text.zig` | characters without ink are shown as they are | files | red |
| `src/channels.zig` | a request without an answer keeps the later ones waiting | server | red |
| `src/transport.zig` | IGNORE messages bring no new keys | transport | red |
