$T | wc -l
$T | head -1
$T | awk '{print NF}' | sort -u
$T -e | awk '$1==1{print $2,$4}'
$T aux | head -1
$T aux | awk '$2==1{print $1,$11}'
$T -ef | head -1
$T -ef | awk '$2==1{print $1,$3,$8,$9}'
$T -p 1
$T -p 1 -o pid,ppid,comm
$T -p 1 -o pid=,comm=
$T -p 1 -o pid,user,args
$T -o pid= -p $$ | wc -l
$T -p 999999
$T -C bash -o comm= | sort -u
$T -u root -o user= | sort -u
$T -eo pid | head -2
$T -e --no-headers | awk '$1==1' | wc -l
$T -e --sort=-pid -o pid= | head -400 | awk 'NR>1&&$1>p{print "bad"}{p=$1}'
$T --bogus
$T -f -p 1 | wc -l
$T -l -p 1 | head -1
$T ax | head -1
$T -p 1 -o stat,ni,tty,time
$T -p 1 -o bogus
$T --ppid 0 -o pid,comm
