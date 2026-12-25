# a pipeline, a loop and an exit code
s=$OUT/bin/sh; [ "$($s -c "echo hi | cat")" = hi ]; [ "$($s -c "for i in 1 2 3; do echo \$i; done | wc -l | tr -d \" \"")" = 3 ]; c=0; $s -c "exit 7" || c=$?; [ $c = 7 ]
