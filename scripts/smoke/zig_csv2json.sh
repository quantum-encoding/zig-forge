# quoted CSV fields come out as the JSON Python reads from the same file
printf 'name,note\nAnn,"a ""q"", b"\nBob,\n' > a.csv
$OUT/bin/zig-csv2json a.csv > a.json || $OUT/bin/zig-csv2json < a.csv > a.json
python3 -c 'import csv,json;a=json.load(open("a.json"));b=list(csv.DictReader(open("a.csv")));print(a,b);assert [{k:(v or "") for k,v in r.items()} for r in a]==b'
