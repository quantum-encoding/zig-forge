# Markdown to DOCX and back; Python's zipfile and XML parser read it
printf '# Title\n\nSome **bold** text.\n\n- one\n- two\n' > a.md
$OUT/bin/zig-docx a.md --to-docx -o a.docx
python3 -c 'import zipfile,xml.dom.minidom as m;z=zipfile.ZipFile("a.docx");assert z.testzip() is None;assert "bold" in m.parseString(z.read("word/document.xml")).toxml()'
$OUT/bin/zig-docx a.docx | tee b.md; grep -q '\*\*bold\*\*' b.md
