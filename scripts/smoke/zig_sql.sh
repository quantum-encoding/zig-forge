# arithmetic, a join and an error
s=$OUT/bin/zig-sql; [ "$($s :memory: "SELECT 6*7")" = 42 ]
[ "$($s :memory: "CREATE TABLE t(a,b); INSERT INTO t VALUES(1,2),(2,3); SELECT x.b FROM t x JOIN t y ON x.a=y.b")" = 3 ]
! $s :memory: "SELEKT 1"
