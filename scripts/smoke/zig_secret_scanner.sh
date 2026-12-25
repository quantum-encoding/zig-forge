# finds a planted key and passes a clean file
mkdir a b; printf 'aws_key = "AKIA%s"\n' IOSFODNN7ABCDEFG > a/x.py; echo 'print(1)' > b/x.py
$OUT/bin/zss scan b; ! $OUT/bin/zss scan a > o; cat o; grep -q x.py o
