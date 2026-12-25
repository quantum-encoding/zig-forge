# both programs answer, and the CLI says when no daemon runs
# os: linux
$OUT/bin/claude-shepherd --version; $OUT/bin/shepherd --help; $OUT/bin/shepherd status || true
