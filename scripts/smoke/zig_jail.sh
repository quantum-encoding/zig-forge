# runs a program under the minimal profile, read-only and without a network, and refuses an unknown profile
# os: linux
J="$OUT/bin/zig-jail --profile-dir=$SRC/profiles"
$J --profile=minimal -- /bin/echo hello | grep -q hello
! $J --profile=shell-readonly -- /bin/sh -c "echo x > $PWD/written"
test ! -e written
! $J --profile=nosuch -- /bin/echo hello
