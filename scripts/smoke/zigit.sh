# git accepts a repository that zigit wrote
z=$OUT/bin/zigit; $z init r; cd r; echo hello > f; [ "$($z hash-object -w f)" = "$(git hash-object f)" ]; $z update-index --add f; git fsck --full; [ "$(git ls-files)" = f ]
