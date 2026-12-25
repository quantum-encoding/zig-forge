# the demo runs, and every SVG it leaves is well-formed XML
$OUT/bin/chart-demo; ls -R; find . -name "*.svg" -exec python3 -c "import sys,xml.dom.minidom as m;m.parse(sys.argv[1])" {} \;
