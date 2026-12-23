!setup
mkdir -p r/bin; cp /bin/busybox r/bin/sh 2>/dev/null
!end
$T
$T r
$T r /bin/sh -c 'echo x'
[root] $T r /bin/sh -c 'echo in; pwd; ls /'
[root] $T / /bin/echo hi
[root] $T / /bin/pwd
[root] $T --skip-chdir / /bin/pwd
[root] $T --skip-chdir r /bin/pwd
[root] $T --userspec=1000:1000 / /usr/bin/id
[root] $T --userspec=t / /usr/bin/id
[root] $T --userspec=1000 / /usr/bin/id
[root] $T --userspec=:1000 / /usr/bin/id
[root] $T --userspec=nosuch / /usr/bin/id
[root] $T --userspec=t --groups=4,5 / /usr/bin/id
[root] $T --userspec=t --groups= / /usr/bin/id
[root] $T --groups=adm / /usr/bin/id
[root] $T r nosuch
[root] $T nodir /bin/sh
[root] $T / /etc/passwd
[root] $T / /bin/sh -c 'exit 5'
[root] $T --bogus
[root] echo 'echo $0' | $T r
[root] $T / false
[root] $T / id -u
