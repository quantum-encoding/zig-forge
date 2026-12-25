# one agent from init to complete, its manifest parsed by Python
d=$OUT/bin/duckagent-scribe; export HOME=$PWD
$d init --agent-id 001 --batch-id b1 --task 'say "hi"' --provider claude --max-turns 5 --retry-number 0 --crucible-path /x --pid 1
$d complete --agent-id 001 --batch-id b1 --status SUCCESS --turns-taken 2 --tokens-used 30
$d query --batch-id b1 --status SUCCESS >o 2>&1; cat o; grep -q 001 o
$d lineage --agent-id 001 --batch-id b1
python3 - <<'P'
import json,glob
f,=glob.glob("eternal-logs/**/manifest.json",recursive=True); m=json.load(open(f))
assert m["execution"]["status"]=="SUCCESS" and m["execution"]["completed_at"] and 'say \\"hi\\"' in json.dumps(m)
P
