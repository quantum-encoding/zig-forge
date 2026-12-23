# u: records of every type, as glibc writes them on this processor. cut: ends in the middle of one.
!setup
python3 -c 'import platform,struct
F="<hxxi32s4s32s256shhiIi16s20x" if platform.machine()=="x86_64" else "<hxxi32s4s32s256shhqqq16s24x"
def r(t,p,l,i,u,h,s,a=0,b=0): return struct.pack(F,t,p,l,i,u,h,a,b,0,s,5,b"")
R=[r(2,0,b"~",b"~~",b"reboot",b"6.1",1700000000),r(1,20021,b"~",b"~~",b"runlevel",b"6.1",1700000100),r(6,700,b"tty1",b"1",b"LOGIN",b"",1700000200),r(5,800,b"tty2",b"2",b"",b"",1700000201),r(7,1,b"pts/950",b"/950",b"root",b"10.0.0.1",1700000300),r(7,2,b"pts/977",b"/977",b"averyveryverylonguser",b"host.example.org:0.1",1700000400),r(7,3,b"zz",b"abcd",b"u"*32,b"h"*256,1700000500),r(8,900,b"pts/1",b"ts/1",b"",b"",1700000600,15,3),r(3,0,b"|",b"",b"date",b"",1700000650),r(4,0,b"{",b"",b"date",b"",1700000700),r(9,5,b"x",b"",b"acct",b"",1),r(0,0,b"",b"",b"",b"",0),r(7,9,b"tty9",b"9",b"",b"",1700000800),r(7,99999999,b"zz",b"z",b"dead",b"",2147483647),r(7,4,b"neg",b"n",b"neg",b"",4294967291),r(1,78*256+51,b"~",b"~~",b"runlevel",b"",1700000900),r(7,6,b"zq",b"q",b"bob",b"",1700001000)]
open("u","wb").write(b"".join(R))'
python3 -c 'import random; random.seed(1); open("junk","wb").write(random.randbytes(4000))'
head -c 2000 u > cut; head -c 100 u > tiny; : > empty; mkdir d; cat u u u u > big; TZ=UTC; export TZ
!end
$T
$T u
$T big
$T cut
$T tiny
$T empty
$T d
$T nofile
$T a b
$T --bogus
$T -x
$T /dev/null
$T /var/log/wtmp
$T u > /dev/full
$T -- u
$T < u
# Without systemd or utmp: a /run of its own.
[root,nofs] unshare --mount --propagation private sh -c 'mount -t tmpfs none /run && $T'
