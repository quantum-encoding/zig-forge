# says what it needs when there is no key
! env -u ANTHROPIC_API_KEY $OUT/bin/zigix-chat 2>o; grep -q ANTHROPIC_API_KEY o
