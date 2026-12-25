# the clock counts up, and the graph of mock data is well-formed XML
c=$OUT/bin/chronos-ctl; $c next; $c next; $c tick
# The graph and the other D-Bus programs are built on Linux only.
[ -e $OUT/bin/cognitive-graph ] || exit 0
$OUT/bin/cognitive-graph --no-dbus --output g.svg; python3 -c "import xml.dom.minidom as m;m.parse(\"g.svg\")"
