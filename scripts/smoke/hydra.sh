# finds no GPU driver and says so
# os: linux
[ -e /dev/nvidia0 ] && { $OUT/bin/hydra; exit; }
c=0; $OUT/bin/hydra >o 2>&1 || c=$?; [ $c = 1 ]; grep -q NoGpu o
