# finds the pair of equal files and not the third
mkdir d; head -c 9000 /dev/urandom > d/a; cp d/a d/b; head -c 9000 /dev/urandom > d/c
$OUT/bin/zdedupe d -f json > o.json; cat o.json; python3 -c 'import json;s=json.dumps(json.load(open("o.json")));assert "d/a" in s and "d/b" in s and "d/c" not in s'
