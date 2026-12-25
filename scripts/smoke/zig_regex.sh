# zrx finds groups, places in a stream, and replaces; it says no when nothing matches
z=$OUT/bin/zrx
[ "$(printf 'John Smith, Ann Lee\n' | $z -r '\2 \1' '(\w+) (\w+)')" = "Smith John, Lee Ann" ]
[ "$(printf 'k=v\nx = yy\n' | $z -g '(\w+)\s*=\s*(\w+)')" = "$(printf 'k=v\tk\tv\nx = yy\tx\tyy')" ]
[ "$(head -c 3000000 /dev/zero | tr '\0' a | (cat; printf 'needle') | $z -b needle)" = 3000000-3000006 ]
! printf abc | $z -q x
status=0; $z '(' /dev/null 2>/dev/null || status=$?; [ $status = 2 ]
