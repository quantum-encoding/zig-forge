# a message sent with logger comes back from zlog
# os: linux
$OUT/bin/zlogd --dir d --socket $PWD/s --kmsg none & p=$!; trap "kill $p" EXIT; sleep 1; logger -u $PWD/s -t smoke "hello log"; sleep 1; $OUT/bin/zlog --dir d | tee o; grep -q "hello log" o
