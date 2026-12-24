$T | tail -n +2 | wc -l | awk '{print ($1>0)}'
$T | head -1
$T -e | grep -E '^ *(1|2) '
$T aux | head -1
$T aux | awk '$2<3{$3=$10="";print}'
# A time zone where midnight was less than an hour ago: older processes show a date.
TZ=XXX+$(date -u +%H) $T aux | awk '$2<3{$3=$10="";print}'
TZ=XXX+$(date -u +%H) $T -ef | awk '$2<3{$4=$7="";print}'
TZ=XXX+$(date -u +%H) $T -o pid,start_time,bsdstart,start,stime -p 1
$T aux | awk '$2<3{print index($0, $9), index($0, $10), length($9)}'
$T -ef | head -1
$T -ef | awk '$2<3{$4=$7="";print}'
$T -F | head -1
$T ax | head -1
$T ax | grep -E '^ *(1|2) ' | cut -c1-22,29-
$T -l -p 1 | cut -c1-30,33-60
$T -ly -p 1 | cut -c1-30
$T l 2 | cut -c1-60
$T j 2
$T -j -p 1 | cut -c1-32
$T v 2
$T -p 1
$T -p 1,2 -o pid,ppid,comm
$T -p "1 2" -o pid,ppid,comm
$T -p 1 -o pid=,comm=
$T -p 1 -o pid= -o comm=
$T -p 1 -o pid=X,user=LONGNAME
$T -p 1 -o user,pid,tty,stat,start,args
$T -p 1 -o lstart
$T -p 1 -o ni,pri,cls,rtprio,f,flags,s,state,pgid,sid,sess,tpgid
$T -p 1 -o uid,ruid,gid,rgid,egid,euid,group,rgroup,ruser,euser,comm
$T -p 1 -o cmd,pid
$T -p 1 -o comm,pid
$T -p 2 -o stat,ni,tty,vsz,rss,args
$T -p 999999
$T -p 999999 -o pid=
$T -p 1 --no-headers -o pid
$T -C systemd -o pid,comm | head -2
$T -C nosuch
$T -u root -o user= | sort -u
$T -U 0 -o ruid= | sort -u
$T -G root -o rgid= | sort -u
$T -u nosuch 2>&1 | head -1
$T --ppid 0 -o pid,comm
$T -eo pid | head -2
$T -e --no-headers | awk '$1==1' | wc -l
$T -e --sort=-pid -o pid= | head -400 | awk 'NR>1&&$1>p{print "bad"}{p=$1}'
$T -e --sort=pid -o pid= | head -3
$T -e --sort bogus 2>&1 | head -1
$T -N -p 1 -o pid= | head -1
$T h -p 1 -o pid
$T 1 | wc -l
$T -1 | wc -l
$T 1 2 | wc -l
$T 1,2 | wc -l
$T p 1 o pid,comm
$T U root o user= | sort -u
$T -aux | head -1
$T -t ? -o tty= | sort -u
$T -t nosuch 2>&1 | head -1
$T --bogus 2>&1 | head -4
$T -p 2>&1 | head -1
$T -p x 2>&1 | head -1
$T -C 2>&1 | head -1
$T -p 1 -o bogus 2>&1 | head -1
$T xx- 2>&1 | head -1
$T -eH -o pid,comm | grep -E '^ *(1|2|3) ' | sort
$T -e --forest -o pid,comm | grep -E '^ *(1|2|3) ' | sort
[nostderr] sleep 91.5 & sleep .2; $T -p $! -o ni,args; nice -n 7 sleep 91.6 & sleep .2; $T -p $! -o ni,stat; kill %1 %2
[nostderr] (sleep 0 & exec sleep 1.7) & sleep .5; $T --ppid $! -o stat,comm,args; wait
bash -c 'exec -a "$(printf "a\tb\033[1mc")" sleep 92.5' & sleep .3; $T -p $! -o args; kill $!
$T -e > /dev/full
script -qec "stty cols 40; $T -ef" /dev/null | awk '{sub(/\r$/,"")} length>m{m=length} END{print (m<=40)}'
script -qec "$T -o tty= -p \$\$" /dev/null | sed 's/[0-9]//g'
