# the RFC 6455 handshake answer, and the TCP demo
$OUT/bin/socket-demo handshake "dGhlIHNhbXBsZSBub25jZQ==" | grep -q 's3pPLMBiTxaQ9kYGzzhZRbK+xOo='
$OUT/bin/socket-demo decode 810548656c6c6f | grep -q Hello
$OUT/bin/socket-demo tcp
