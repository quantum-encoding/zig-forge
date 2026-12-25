# writes a PNG and an SVG code
$OUT/bin/zigqr encode "https://ziglang.org" -o a.png
python3 -c 'import zlib,struct;d=open("a.png","rb").read();assert d[:8]==b"\x89PNG\r\n\x1a\n";i=8
while i<len(d):
 n,=struct.unpack(">I",d[i:i+4]);assert zlib.crc32(d[i+4:i+8+n])==struct.unpack(">I",d[i+8+n:i+12+n])[0];i+=12+n'
$OUT/bin/zigqr encode "Hello World" --svg --ec H -o a.svg
python3 -c 'import xml.dom.minidom as m;m.parse("a.svg")'
