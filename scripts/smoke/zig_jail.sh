# runs a program under the minimal profile and refuses an unknown profile
# os: linux
cp -r $SRC/profiles .; $OUT/bin/zig-jail --profile=minimal -- /bin/echo hello | grep -q hello
! $OUT/bin/zig-jail --profile=nosuch -- /bin/echo hello
