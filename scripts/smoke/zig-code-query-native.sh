# says which login it needs
! env -u ZCQ_AUTH -u ZCQ_USER -u ZCQ_PASS $OUT/bin/zig-code-query stats 2>o; grep -q ZCQ_USER o
