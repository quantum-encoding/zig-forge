#!/bin/bash
# gRPC's interoperability tests between this library and grpc-go, both ways, over plain TCP
# and over TLS.
#
#     grpc_interop.sh BIN GO_CLIENT GO_SERVER     BIN: examples/grpc/zig-out/bin
#
# GO_CLIENT and GO_SERVER are ./interop/client and ./interop/server of grpc-go, built.
set -u
bin=$1 go_client=$2 go_server=$3
d=$(mktemp -d)
pids=()
trap 'kill "${pids[@]}" 2>/dev/null; wait 2>/dev/null' EXIT
p=${PORT:-18400}

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj /CN=test-ca \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign -keyout $d/ca.key -out $d/ca.pem 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=x -keyout $d/key.pem -out $d/csr 2>/dev/null
printf 'subjectAltName=DNS:test.example\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' > $d/ext
openssl x509 -req -in $d/csr -CA $d/ca.pem -CAkey $d/ca.key -CAcreateserial -days 2 -extfile $d/ext -out $d/leaf.pem 2>/dev/null

$bin/grpc-server $p 2> $d/s1 & pids+=($!)
$bin/grpc-server $((p + 1)) $d/leaf.pem $d/key.pem 2> $d/s2 & pids+=($!)
$go_server -port $((p + 2)) > $d/s3 2>&1 & pids+=($!)
$go_server -port $((p + 3)) -use_tls -tls_cert_file $d/leaf.pem -tls_key_file $d/key.pem > $d/s4 2>&1 & pids+=($!)
for i in 0 1 2 3; do for _ in $(seq 100); do (: < /dev/tcp/127.0.0.1/$((p + i))) 2>/dev/null && break; sleep 0.05; done; done

tests="empty_unary large_unary client_streaming server_streaming ping_pong empty_stream timeout_on_sleeping_server
cancel_after_begin cancel_after_first_response custom_metadata status_code_and_message special_status_message
unimplemented_method unimplemented_service rpc_soak channel_soak"
one() { # name, then a command
    local name=$1; shift
    if timeout 30 "$@" > "$d/out.${name//\//-}" 2>&1; then echo "PASS $name"; else echo "FAIL $name: $(tail -c 300 "$d/out.${name//\//-}" | tr '\n' ' ')"; fi
}
for t in $tests; do
    one "go-client/plain/$t" $go_client -server_host 127.0.0.1 -server_port $p -test_case $t &
    one "go-client/tls/$t" $go_client -server_host 127.0.0.1 -server_port $((p + 1)) -use_tls -use_test_ca -ca_file $d/ca.pem -server_host_override test.example -test_case $t &
    [ $(jobs -r | wc -l) -gt 12 ] && wait -n
done > $d/r1
ours() { # name, port, arguments
    local name=$1 port=$2; shift 2
    timeout 60 $bin/grpc-client 127.0.0.1 $port "$@" all 2>&1 | sed "s#^\(PASS\|FAIL\) #\1 $name/#"
}
{ ours our-client/plain $((p + 2)); ours our-client/tls $((p + 3)) --tls test.example $d/ca.pem
  ours ourselves/plain $p; ours ourselves/tls $((p + 1)) --tls test.example $d/ca.pem; } > $d/r2
sleep 1
wait $(jobs -p | grep -vxF "$(printf '%s\n' "${pids[@]}")") 2>/dev/null
cat $d/r1 $d/r2 | sort | grep -v ^PASS
echo "$(cat $d/r1 $d/r2 | grep -c ^PASS) passed, $(cat $d/r1 $d/r2 | grep -vc ^PASS) other lines"
grep -h . $d/s1 $d/s2 | grep -v listening | sort | uniq -c
! cat $d/r1 $d/r2 | grep -qv ^PASS
