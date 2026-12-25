# an invoice and a presentation; pdftotext reads the invoice, and a sealed copy verifies until it is changed
$OUT/bin/pdf-gen $SRC/test-crypto-invoice.json i.pdf; $OUT/bin/pdf-gen --presentation $SRC/test_presentation.json p.pdf; head -c 5 p.pdf | grep -q "%PDF-"
if command -v pdftotext >/dev/null; then pdftotext i.pdf - | tee t; grep -qi invoice t; fi
printf "%064d" 7 > seed; $OUT/bin/pdf-seal sign i.pdf s.pdf @seed; $OUT/bin/pdf-seal verify s.pdf --key @seed
python3 -c "b=bytearray(open(\"s.pdf\",\"rb\").read()); b[100]^=1; open(\"x.pdf\",\"wb\").write(b)"; ! $OUT/bin/pdf-seal verify x.pdf --key @seed
