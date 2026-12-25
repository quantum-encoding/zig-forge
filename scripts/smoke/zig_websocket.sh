# the RFC 6455 handshake answer and the "Hello" frame
$OUT/bin/websocket-demo handshake "dGhlIHNhbXBsZSBub25jZQ==" | grep -q 's3pPLMBiTxaQ9kYGzzhZRbK+xOo='
$OUT/bin/websocket-demo decode 810548656c6c6f | grep -q Hello
$OUT/bin/websocket-demo demo
