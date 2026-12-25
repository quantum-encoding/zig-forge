# writes SVG that an XML parser reads
$OUT/bin/zig-silicon bitfield MODER A:2 B:2 C:28 > o.svg; ls; cat o.svg | head -3
$OUT/bin/zig-silicon demo; for f in *.svg; do [ ! -s $f ] || python3 -c 'import sys,xml.dom.minidom as m;m.parse(sys.argv[1])' $f; done; ls *.svg
