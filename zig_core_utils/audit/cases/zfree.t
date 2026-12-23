$T | awk '{print $1, NF}'
$T | awk 'NR==2{print $2}'
$T -b | awk 'NR==2{print $2}'
$T -m | awk 'NR==2{print $2}'
$T -g | awk 'NR==2{print $2}'
$T -h | awk 'NR==2{print $2}'
$T -t | awk '{print $1}'
$T -w | head -1
$T -l | awk '{print $1}'
$T --si -m | awk 'NR==2{print $2}'
$T --bogus
$T -k | head -1
# The figures move, so most cases look at units and layout.
$T | cut -c1-20
$T -w | cut -c1-20
$T -l | cut -c1-20
$T -t -v -l -w | cut -c1-20
$T -v | cut -c1-20
$T -L | tr -d ' 0-9'
$T -L | wc -c
for u in kilo mega giga tera peta tebi pebi bytes kibi mebi gibi; do $T --$u | cut -c1-20; done
$T -h | cut -c1-20; $T -h --si | cut -c1-20; $T --si | cut -c1-20; $T --si -k | cut -c1-20; $T --si -m | cut -c1-20; $T --si -g | cut -c1-20; $T --kilo --si | cut -c1-20
$T | awk '{print length}'
$T -w | awk '{print length}'
$T -s .1 -c 3 | cut -c1-20
$T -c 2 | cut -c1-20
$T -L -s .1 -c 2 | tr -d ' 0-9'
[nostderr] timeout .35 $T -s .1 | grep -c Mem
$T -s 0
$T -s -1
$T -s x
$T -s 1m
$T -s
$T -c 0
$T -c x
$T -c -1
$T -c 99999999999999999999
$T -c 1 | cut -c1-20
$T -b -k
$T -h -m | cut -c1-20
$T x
$T > /dev/full
$T -x
