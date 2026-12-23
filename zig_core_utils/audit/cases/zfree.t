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
