#!/bin/bash
# Usage: gnu_parity.sh PROGRAM. What zmore shows on a terminal and does to files, with
# results written out here, so it runs where there is no more from util-linux; the
# comparison with that is in ../audit/cases/zmore.t. Its small working folder stays in
# the system's temporary folder.
case $1 in /*) Z=$1 ;; *) Z=$PWD/$1 ;; esac
SCREEN=$(cd "$(dirname "$0")/../../audit" && pwd)/screen.py
D=$(mktemp -d); cd "$D" || exit 1; fails=0; n=0
is() { n=$((n + 1)); [ "$2" = "$3" ] || { echo "FAIL: $1: expected [$2], got [$3]"; fails=$((fails + 1)); }; }
# The screen after the last key.
last() { python3 "$SCREEN" "$@" | awk '/^-- .*still running/ { next } /^-- / { t = ""; next } { t = t $0 "|" } END { print t }'; }
modes='stty -a | grep -q " icanon" && stty -a | grep -q " echo " && echo yes'
export SHELL=/bin/sh; case $(uname) in Darwin) export LC_ALL=en_US.UTF-8 ;; *) export LC_ALL=C.UTF-8 ;; esac
seq 1 60 > f; seq 101 112 > g

is "a page and the prompt" "1|2|3|--More--(3%)|" "$(last 4 40 '' "$Z" f)"
is "the next page" "4|5|6|--More--(7%)|" "$(last 4 40 ' ' "$Z" f)"
is "a line" "2|3|4|--More--(4%)|" "$(last 4 40 '\r' "$Z" f)"
is "back" "...back 1 page|1|2|3|4|--More--(4%)|" "$(last 6 40 ' b' "$Z" -n 4 f)"
is "a search" "28|29|30|31|--More--(49%)|" "$(last 5 40 '/30\r' "$Z" -n 5 f)"
is "a search without result stays" "7|8|9|--More--(10%)|" "$(last 4 40 '/zz\r  ' "$Z" f)"
is "and says so" "2|3|Pattern not found|" "$(last 4 40 '/zz\r' "$Z" f | cut -d'|' -f2-)"
is "back in what cannot be read twice" "1|2|3|--More--|" "$(last 4 40 '  bb' bash -c "cat f | '$Z' -p")"
is "quit" "1|2|3|status 0|" "$(last 4 40 'q' "$Z" f)"
is "files after each other" "::::::::::::::|f|::::::::::::::|--More--(0%)|" "$(last 4 40 ':n ' "$Z" g f)"
printf 'x\n%.0s' 1 2 3 4 5 6 > "it's; touch bad"
is "a file name is one word in a command" "it's; touch bad" "$(last 9 40 '!echo %\r' "$Z" -n 2 "it's; touch bad" | tr '|' '\n' | grep "^it's")"
is "and runs nothing" no "$([ -e bad ] && echo yes || echo no)"
is "the editor gets line and name" "+1 it's; touch bad" "$(EDITOR='echo +1' last 9 40 'v' "$Z" -n 2 "it's; touch bad" | tr '|' '\n' | grep -o "+1 it's.*")"
is "the terminal is as before" yes "$(last 6 200 'q' bash -c "'$Z' f; $modes" | grep -o yes)"
is "also after an interrupt" yes "$(last 6 200 '^c' bash -c "trap : INT; '$Z' f; $modes" | grep -o yes)"
is "a terminal that knows no sequences" "1|2|3|--More--(3%)|" "$(last 4 40 '' python3 -c 'import os,sys; os.environ["TERM"]="dumb"; os.execv(sys.argv[1],sys.argv[1:])' "$Z" f)"
is "no terminal: a plain copy" "$(cat f)" "$(cat f | "$Z")"
is "with the names of files" ":::::::::::::: g ::::::::::::::" "$("$Z" g f < /dev/null | head -3 | tr '\n' ' ' | sed 's/ $//')"
ended() { python3 - "$Z" "$1" <<'P'
import os, pty, select, signal, sys, time
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[1], [sys.argv[1], "f"])
select.select([fd], [], [], 10)
time.sleep(.5)
if sys.argv[2] == "gone": os.close(fd)
else: os.kill(pid, signal.SIGTERM)
for _ in range(100):
    p, st = os.waitpid(pid, os.WNOHANG)
    if p: break
    # macOS lets a program end only once its last output has been read.
    if sys.argv[2] != "gone" and select.select([fd], [], [], .05)[0]:
        try: os.read(fd, 4096)
        except OSError: pass
    time.sleep(.05)
else: os.kill(pid, signal.SIGKILL); st = -1
print(os.waitstatus_to_exitcode(st) if st >= 0 else "still running")
P
}
is "it ends by the signal when its terminal goes" -1 "$(ended gone)"
is "and when it is told to end" -15 "$(ended term)"
"$Z" nofile < /dev/null > /dev/null 2>&1; is "a missing file" 1 $?
echo "$((n - fails))/$n tests passed"
exit $((fails > 0))
