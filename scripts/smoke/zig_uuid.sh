# v5 and v3 UUIDs equal Python's, v7 sorts by time
z=$OUT/bin/zuuid
[ "$($z v5 dns python.org | tr -d '[:space:]')" = "$(python3 -c 'import uuid;print(uuid.uuid5(uuid.NAMESPACE_DNS,"python.org"))')" ]
[ "$($z v3 dns python.org | tr -d '[:space:]')" = "$(python3 -c 'import uuid;print(uuid.uuid3(uuid.NAMESPACE_DNS,"python.org"))')" ]
$z -n 50 v7 > ids; [ "$(sort -u ids | wc -l)" -eq 50 ]; cut -c1-13 ids > t; sort -c t
$z parse "$(head -1 ids)" | grep -q 7
