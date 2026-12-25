# the demo issues and checks tokens
$OUT/bin/token-service | tee o; grep -q 'demo complete' o
