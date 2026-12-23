"""Writes src/testdata/word_constructs.docx: the WordprocessingML that Word
produces for constructs a reader can lose without an error (text boxes with
their compatibility fallback, notes, moved and deleted text, symbols, several
pictures in one run, merged and nested table cells, list labels, numbering set
by a style). The element structure follows ECMA-376 Part 1; the text is
invented.

    python3 tests/make_word_constructs.py src/testdata   (needs Pillow)

The expected text in tier1_anchors.zig was read from the same file by
LibreOffice Writer (soffice --headless --convert-to txt:Text).
"""
import io
import pathlib
import sys
import zipfile

from PIL import Image

O = pathlib.Path(sys.argv[1])
W='xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" xmlns:wps="http://schemas.microsoft.com/office/word/2010/wordprocessingShape" xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture" xmlns:v="urn:schemas-microsoft-com:vml" xmlns:w14="http://schemas.microsoft.com/office/word/2010/wordml"'
def r(t,p=""): return f'<w:r>{"<w:rPr>"+p+"</w:rPr>" if p else ""}<w:t xml:space="preserve">{t}</w:t></w:r>'
def p(*x,pr=""): return f'<w:p>{"<w:pPr>"+pr+"</w:pPr>" if pr else ""}{"".join(x)}</w:p>'
def tc(*x,pr=""): return f'<w:tc><w:tcPr><w:tcW w:w="2000" w:type="dxa"/>{pr}</w:tcPr>{"".join(x)}</w:tc>'
def tr(*x,pr=""): return f'<w:tr>{"<w:trPr>"+pr+"</w:trPr>" if pr else ""}{"".join(x)}</w:tr>'
def tbl(n,*x): return '<w:tbl><w:tblPr><w:tblW w:w="0" w:type="auto"/></w:tblPr><w:tblGrid>'+'<w:gridCol w:w="2000"/>'*n+f'</w:tblGrid>{"".join(x)}</w:tbl>'
def pic(rid,n): return f'<w:drawing><wp:inline><wp:extent cx="300000" cy="300000"/><wp:docPr id="{n}" name="P{n}"/><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic><pic:nvPicPr><pic:cNvPr id="{n}" name="P{n}"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed="{rid}"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="300000" cy="300000"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing>'
box=lambda t:f'<mc:AlternateContent><mc:Choice Requires="wps"><w:drawing><wp:inline><wp:extent cx="2000000" cy="500000"/><wp:docPr id="9" name="Box"/><a:graphic><a:graphicData uri="http://schemas.microsoft.com/office/word/2010/wordprocessingShape"><wps:wsp><wps:cNvSpPr txBox="1"/><wps:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="2000000" cy="500000"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></wps:spPr><wps:txbx><w:txbxContent>{p(r(t))}</w:txbxContent></wps:txbx><wps:bodyPr/></wps:wsp></a:graphicData></a:graphic></wp:inline></w:drawing></mc:Choice><mc:Fallback><w:pict><v:shape><v:textbox><w:txbxContent>{p(r(t))}</w:txbxContent></v:textbox></v:shape></w:pict></mc:Fallback></mc:AlternateContent>'
num=lambda i,l=0:f'<w:numPr><w:ilvl w:val="{l}"/><w:numId w:val="{i}"/></w:numPr>'
body="".join([
 p(r("Definitions"),pr='<w:pStyle w:val="Heading1"/>'),
 p(r("Payment"),pr='<w:pStyle w:val="Heading1"/>'),
 p(r("Late payment"),pr='<w:pStyle w:val="Heading2"/>'),
 p(r("Style numbered one"),pr='<w:pStyle w:val="ListNumber"/>'),p(r("Style numbered two"),pr='<w:pStyle w:val="ListNumber"/>'),
 p(r("Direct alpha"),pr=num(3)),p(r("Direct beta"),pr=num(3)),
 p(r("Non"),'<w:r><w:noBreakHyphen/></w:r>',r("breaking, "),'<w:r><w:sym w:font="Wingdings" w:char="F0FC"/></w:r>',r(" ticked, line one"),'<w:r><w:cr/></w:r>',r("line two.")),
 p(r("Before box "),f'<w:r>{box("TEXT IN A BOX")}</w:r>',r(" after box.")),
 p('<w:moveFrom w:id="1" w:author="A">'+r("MOVED SENTENCE. ")+'</w:moveFrom>',r("Stays. "),'<w:moveTo w:id="2" w:author="A">'+r("MOVED SENTENCE. ")+'</w:moveTo>','<w:del w:id="3" w:author="A"><w:r><w:delText>GONE</w:delText></w:r></w:del>','<w:ins w:id="4" w:author="A">'+r("Inserted.")+'</w:ins>'),
 p(r("Clause with a note"),'<w:r><w:footnoteReference w:id="2"/></w:r>',r(" and more.")),
 p('<w:r><w:t xml:space="preserve">Two pictures: </w:t>'+pic("rId5",1)+pic("rId6",2)+'<w:t xml:space="preserve"> done.</w:t></w:r>'),
 p('<w:hyperlink r:id="rId7">'+r("query link")+'</w:hyperlink>',r(" struck ",'<w:strike/>'),r("2 * 3 * 4 = 24, a|b, [x](y), `q`")),
 tbl(3,tr(tc(p(r("H1"))),tc(p(r("H2"))),tc(p(r("H3")))),
   tr(tc(p(r("spans two")),pr='<w:gridSpan w:val="2"/>'),tc(p(r("third")))),
   tr(tc(p(r("under H2|x"))),tc(p(r("under H3"),'<w:r><w:br/></w:r>',r("second line"))),pr='<w:gridBefore w:val="1"/>'),
   tr(tc(p(r("outer a"))),tc(tbl(2,tr(tc(p(r("inner 1"))),tc(p(r("inner 2")))),tr(tc(p(r("inner 3"))),tc(p(r("inner 4"))))),p(r("outer b"))),tc(p(r("outer c")))),
   tr(tc(p('<w:r>'+pic("rId5",3)+'</w:r>')),tc(p(r("beside picture"))),tc(p()))),
 p(r("After the table.")),
])
lvl=lambda i,f,t:f'<w:lvl w:ilvl="{i}"><w:start w:val="1"/><w:numFmt w:val="{f}"/><w:lvlText w:val="{t}"/></w:lvl>'
numbering=f'<w:numbering {W}><w:abstractNum w:abstractNumId="0">{lvl(0,"decimal","%1.")}{lvl(1,"decimal","%1.%2")}</w:abstractNum><w:abstractNum w:abstractNumId="1">{lvl(0,"decimal","%1.")}</w:abstractNum><w:abstractNum w:abstractNumId="2">{lvl(0,"lowerLetter","(%1)")}</w:abstractNum>'+"".join(f'<w:num w:numId="{i+1}"><w:abstractNumId w:val="{i}"/></w:num>' for i in range(3))+'</w:numbering>'
st=lambda i,n,x="":f'<w:style w:type="paragraph" w:styleId="{i}"><w:name w:val="{n}"/><w:pPr>{x}</w:pPr></w:style>'
styles=f'<w:styles {W}>'+st("Normal","Normal")+st("Heading1","heading 1",num(1))+st("Heading2","heading 2",num(1,1))+st("ListNumber","List Number",num(2))+'</w:styles>'
foot=f'<w:footnotes {W}><w:footnote w:type="separator" w:id="0"><w:p><w:r><w:separator/></w:r></w:p></w:footnote><w:footnote w:type="continuationSeparator" w:id="1"><w:p/></w:footnote><w:footnote w:id="2">'+p('<w:r><w:footnoteRef/></w:r>',r(" The note &amp; its text."))+'</w:footnote></w:footnotes>'
def png(c):
    f=io.BytesIO(); Image.new("RGB",(8,8),c).save(f,"PNG"); return f.getvalue()
RT="http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
rels=[("rId1","styles","styles.xml",""),("rId2","numbering","numbering.xml",""),("rId3","footnotes","footnotes.xml",""),("rId5","image","media/image1.png",""),("rId6","image","media/image2.png",""),("rId7","hyperlink","https://example.com/?a=1&amp;b=2",' TargetMode="External"')]
R=lambda l:'<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'+"".join(f'<Relationship Id="{i}" Type="{RT}{t}" Target="{g}"{m}/>' for i,t,g,m in l)+'</Relationships>'
CT='<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="png" ContentType="image/png"/>'+"".join(f'<Override PartName="/word/{n}.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.{t}+xml"/>' for n,t in(("document","document.main"),("styles","styles"),("numbering","numbering"),("footnotes","footnotes")))+'</Types>'
with zipfile.ZipFile(O/"word_constructs.docx","w",zipfile.ZIP_DEFLATED) as z:
    X='<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    z.writestr("[Content_Types].xml",CT); z.writestr("_rels/.rels",R([("rId1","officeDocument","word/document.xml","")]))
    z.writestr("word/document.xml",X+f'<w:document {W}><w:body>{body}<w:sectPr/></w:body></w:document>')
    z.writestr("word/_rels/document.xml.rels",R(rels)); z.writestr("word/styles.xml",X+styles); z.writestr("word/numbering.xml",X+numbering); z.writestr("word/footnotes.xml",X+foot)
    z.writestr("word/media/image1.png",png("red")); z.writestr("word/media/image2.png",png("blue"))
