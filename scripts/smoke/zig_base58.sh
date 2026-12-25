# the genesis block address and Bitcoin Core's vector
z=$OUT/bin/zbase58; $z encode 'Hello World!' | grep -q 2NEpo7TZRRrLZSi2U
$z decode 2NEpo7TZRRrLZSi2U | grep -q 'Hello World!'
$z check-decode 1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa; ! $z check-decode 1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNb
