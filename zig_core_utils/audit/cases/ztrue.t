$T
$T x --bogus
$T > /dev/full
$T --help | grep -c display; echo ${PIPESTATUS[0]}
$T --version > /dev/null
$T --help > /dev/full
$T --version x
$T --hel
