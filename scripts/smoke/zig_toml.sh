# reads a TOML file
printf 'title = "x"\n[owner]\nname = "Tom"\nn = [1, 2]\n' > a.toml
$OUT/bin/zig_toml_demo a.toml | tee o; grep -q Tom o
