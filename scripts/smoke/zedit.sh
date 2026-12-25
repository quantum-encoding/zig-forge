# opens a file, takes a letter, saves and quits
echo hello > f; python3 $SRC/../../scripts/smoke/screen.py "X~\x13~\x11" hello $OUT/bin/zedit f; grep -q Xhello f
