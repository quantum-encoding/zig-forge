#!/bin/bash
# Compare with xz: interop-xz.sh XZ WORKDIR FILE...
# WORKDIR has to be new. zig-out/bin/unxz has to be built. Files that xz writes with every
# filter have to come out the same, and damaged files have to be judged as xz does.
set -u
xz=$1 work=$2; shift 2
mkdir "$work" || exit 1
here=$(cd "$(dirname "$0")" && pwd)
unxz=$here/../zig-out/bin/unxz
mkdir "$work"/{in,xz,out,bad}
python3 "$here/xz_inputs.py" code "$work/in" || exit 1
for f in "$@"; do ln -s "$(realpath "$f")" "$work/in/$(basename "$f")"; done

pack() { # NAME INPUT OPTIONS...
    local name=$1 in=$2; shift 2
    "$xz" -T1 -c "$@" "$in" > "$work/xz/$name" || echo "xz failed: $name"
    ln -s "$(realpath "$in")" "$work/in/$name"
}
n=0
for f in "$work"/in/*; do
    b=$(basename "$f")
    pack "$b.1" "$f" -1 --check=crc32 &
    pack "$b.6" "$f" -6 --check=sha256 &
    pack "$b.blocks" "$f" -2 --block-size=300000 --check=crc64 &
    pack "$b.lclppb" "$f" --lzma2=preset=0,dict=4KiB,lc=0,lp=4,pb=4 &
    pack "$b.none" "$f" -0 --check=none &
    pack "$b.lc4" "$f" --lzma2=preset=1,dict=100KiB,lc=4,lp=0,pb=0 &
    wait
    case $b in code.*)
        for x in x86 powerpc ia64 arm armthumb sparc arm64 riscv; do
            pack "$b.$x" "$f" --$x --lzma2=preset=0 &
            pack "$b.$x.start" "$f" --$x=start=4294963200 --lzma2=preset=0 &
            pack "$b.$x.two" "$f" --delta=dist=256 --$x --$x=start=64 --lzma2=preset=0 &
        done; wait ;;
    esac
done
ls "$work/xz" | xargs -P 4 -n 8 bash -c 'cd "$0/xz" && "$1" -o "$0/out" "${@:2}"' "$(realpath "$work")" "$(realpath "$unxz")" > /dev/null 2>&1
for x in "$work"/xz/*; do
    b=$(basename "$x")
    if cmp -s "$work/in/$b" "$work/out/$b"; then n=$((n + 1)); else echo "NOT THE SAME: $b"; fi
done
echo "$n of $(ls "$work/xz" | wc -l) files of xz are the same"

python3 "$here/xz_inputs.py" damage "$work/bad" "$work"/xz/code.x86.{1,6,x86,blocks,none} "$here"/../vectors/xz/*.xz || exit 1
cd "$work/bad" || exit 1
ls | xargs -n 200 "$unxz" 2>&1 | sed 's/^ok [0-9]* \([0-9a-f]*\) \(.*\)/\2 \1/;t;s/^\([A-Za-z]*\) \(.*\)/\2 bad/' | sort > ../ours
judge() {
    local f o
    for f in "$@"; do
        if "$xz" -qq -dc --memlimit=128MiB "$f" > "../out/bad.$f" 2>/dev/null; then echo "$f $(python3 -c 'import sys,zlib;print("%08x"%zlib.crc32(open(sys.argv[1],"rb").read()))' "../out/bad.$f")"; else echo "$f bad"; fi
    done
}
for k in 0 1 2 3 4 5; do judge $(ls | awk "NR % 6 == $k") > ../theirs.$k & done; wait
sort ../theirs.? > ../theirs
diff ../ours ../theirs > ../differences && echo "$(wc -l < ../ours) damaged files are judged the same, $(grep -vc 'bad$' ../ours) of them good" || { echo "DIFFERENT:"; head -20 ../differences; }
