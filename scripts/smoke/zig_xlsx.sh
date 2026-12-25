# a workbook written by Python comes out as JSON
python3 - <<'P'
import zipfile
z=zipfile.ZipFile("a.xlsx","w",zipfile.ZIP_DEFLATED); n='xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"'
z.writestr("[Content_Types].xml",'<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>')
z.writestr("xl/workbook.xml",f'<workbook {n} xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="S1" sheetId="1" r:id="rId1"/></sheets></workbook>')
z.writestr("xl/_rels/workbook.xml.rels",'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>')
z.writestr("xl/worksheets/sheet1.xml",f'<worksheet {n}><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>name</t></is></c><c r="B1" t="inlineStr"><is><t>n</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>a "q"</t></is></c><c r="B2"><v>42</v></c></row></sheetData></worksheet>')
P
$OUT/bin/zig-xlsx a.xlsx --headers > o.json; cat o.json; python3 -c 'import json;s=json.dumps(json.load(open("o.json")));assert "42" in s and "S1" in s'
