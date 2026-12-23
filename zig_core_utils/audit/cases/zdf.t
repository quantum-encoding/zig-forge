$T / | awk '{print $1,$2,$6}'
$T -h / | awk '{print $1,$2,$6}'
$T -H / | awk '{print $1,$2,$6}'
$T -T / | awk '{print $1,$2,$3,$7}'
$T -k /proc
$T -i / | awk '{print $1,$2,$6}'
$T -P / | head -1
$T -a | sort | awk '{print $1,$NF}' | sort | md5sum
$T | awk '{print $1,$NF}' | sort
$T --total / /tmp | awk '{print $1,$2,$6}'
$T -t tmpfs | awk '{print $1,$NF}' | sort
$T -x tmpfs | awk '{print $1,$NF}' | sort
$T -t nosuchfs
$T nofile
$T nofile / | wc -l
$T --output=source,target /
$T --output=fstype /
$T --output=bogus /
$T -B 1M / | head -1
$T -BG / | awk '{print $1,$2,$6}'
$T -l / | awk '{print $1}'
$T --bogus
$T /dev/null | awk '{print $1,$NF}'
$T /etc/passwd | awk '{print $1,$NF}'
