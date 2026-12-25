# refuses a file that is not a model
$OUT/bin/zig-infer --help >/dev/null 2>&1; echo nothing > m.gguf; ! $OUT/bin/zig-infer info m.gguf
