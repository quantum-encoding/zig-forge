# HTML without the script, and a terminal page without the control characters
printf '# A *b*\n\n[c](javascript:x) <script>d</script> www.e.f\n\n\033]0;g\a\n' > a.md
$OUT/bin/zmarkdown --html a.md | tee o; grep -q '<h1>A <em>b</em></h1>' o; grep -q '<a href="">c</a>' o; grep -q 'href="http://www.e.f"' o; if grep -q '<script' o; then exit 1; fi
$OUT/bin/zmarkdown --color=always --width=40 a.md > o; if grep -q "$(printf '\033]')" o; then exit 1; fi; grep -q "$(printf '\033\[')" o
