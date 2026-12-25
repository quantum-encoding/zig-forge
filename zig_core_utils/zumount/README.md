# zumount

`zumount` detaches file systems on Linux, by directory or source, one, all, or with those below.

It follows umount of util-linux 2.42. What it does, what it does not support, and its comparison
with util-linux are described in [../zmount](../zmount/README.md), whose modules it uses.

With `-a` it leaves `/`, proc, sysfs, devtmpfs, devpts, rpc_pipefs and nfsd alone. A source that is mounted in
several places is refused without `-A`. Without `/proc` only directories can be named.
