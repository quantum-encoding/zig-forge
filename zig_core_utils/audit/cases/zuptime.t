$T | awk '{print $2}'
$T | sed 's/load average.*//; s/^.........//'
$T
$T -p
$T --pretty
$T -s
$T --since
TZ=Asia/Kolkata $T -s | cut -c1-16
TZ=Asia/Kolkata $T | cut -c1-6
$T -ps
$T -sp
$T --bogus
$T x
$T -x
$T -p x
$T > /dev/full
$T -p > /dev/full
# With a made-up running time, in a mount namespace of its own.
[root,nofs] echo '0.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '0.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '59.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '59.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '60.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '60.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '61.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '61.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '120.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '120.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '3599.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '3599.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '3600.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '3600.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '3660.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '3660.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '7260.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '7260.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '86399.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '86399.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '86400.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '86400.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '90000.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '90000.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '93780.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '93780.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '172800.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '172800.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '604800.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '604800.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '604861.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '604861.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '700000.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '700000.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '31449600.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '31449600.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '31536000.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '31536000.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '31536061.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '31536061.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '34000000.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '34000000.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '315360000.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '315360000.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
[root,nofs] echo '400000000.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T' | sed 's/.* up/up/; s/,  *[0-9]* user.*//'
[root,nofs] echo '400000000.50 1.00' > f; unshare --mount --propagation private sh -c 'mount --bind f /proc/uptime && $T -p'
# Without systemd or utmp: a /run of its own.
[root,nofs] unshare --mount --propagation private sh -c 'mount -t tmpfs none /run && $T | cut -c10-'
