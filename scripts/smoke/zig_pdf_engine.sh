# reads the text of a PDF put together by hand
python3 - <<P
objs=[b"<</Type/Catalog/Pages 2 0 R>>",b"<</Type/Pages/Kids[3 0 R]/Count 1>>",b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 300 100]/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>",None,b"<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>"]
s=b"BT /F1 24 Tf 20 40 Td (Hello forge) Tj ET"; objs[3]=b"<</Length %d>>stream\n%s\nendstream"%(len(s),s)
o=b"%PDF-1.4\n"; at=[]
for i,x in enumerate(objs): at.append(len(o)); o+=b"%d 0 obj\n%s\nendobj\n"%(i+1,x)
r=len(o); o+=b"xref\n0 6\n0000000000 65535 f \n"+b"".join(b"%010d 00000 n \n"%a for a in at)+b"trailer<</Size 6/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF\n"%r
open("a.pdf","wb").write(o)
P
$OUT/bin/pdf-text a.pdf | tee t; grep -q "Hello forge" t; $OUT/bin/pdf-info a.pdf; echo no > b.pdf; ! $OUT/bin/pdf-info b.pdf
