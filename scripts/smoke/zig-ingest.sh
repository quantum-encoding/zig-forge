# a dry run over its own source finds its functions
$OUT/bin/zig-ingest $SRC/src --dry-run --verbose 2>&1 | tail -20 | tee o; grep -qE '[1-9][0-9]* (functions|files)|: *[1-9]' o
