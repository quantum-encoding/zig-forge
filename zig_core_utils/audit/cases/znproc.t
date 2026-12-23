$T
$T --all
$T --ignore=1
$T --ignore=100
$T --ignore=x
taskset -c 0 $T
taskset -c 0 $T --all
OMP_NUM_THREADS=2 $T
OMP_THREAD_LIMIT=1 $T
$T x
$T --bogus
