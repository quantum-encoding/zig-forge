# assembles, checks, prints and runs a program; finds the mistake in another
z=$OUT/bin/zbpf
printf 'r0 = 6\nr1 = 7\nr0 *= r1\nexit\n' > a.s; $z asm a.s -o a.bin; $z check a.bin; $z run a.bin | grep -qw '42\|0x2a'
$z dis a.bin | grep -q 'r0 \*= r1'
printf 'r0 = *(u64 *)(r10 - 520)\nexit\n' > b.s; ! $z check b.s
