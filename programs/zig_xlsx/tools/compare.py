#!/usr/bin/env python3
"""Makes workbooks and compares what zig-xlsx reads in them with what openpyxl does.

    python3 -I tools/compare.py zig-out/bin/zig-xlsx SECONDS [SEED]

The XML is made here, not by openpyxl, so that it has what writers seldom write: rows and
cells in any order, without references or in parts, CDATA, comments, UTF-16, prefixes,
parts under other names. Stops with the workbook's path at the first difference.
"""
import datetime
import json
import os
import random
import subprocess
import sys
import tempfile
import time
import warnings
import zipfile

import openpyxl
from openpyxl.utils import get_column_letter

warnings.simplefilter("ignore")
MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
PKG = "http://schemas.openxmlformats.org/package/2006"
TYPE = "application/vnd.openxmlformats-officedocument.spreadsheetml."
FORMATS = {170: "yyyy-mm-dd", 171: "0.00", 172: '"day" 0', 173: "d/m/yy h:mm", 174: "[Red]0;0"}


def text(r):
    return "".join(r.choice(["a", "b ", " ", "é", "😀", "&", "<", ">", '"', "'", "]", "\n", "x" * 40]) for _ in range(r.randrange(1, 9)))


def written(r, s):
    """`s` as character data, in one of the ways XML has for it."""
    out = []
    for c in s:
        kind = r.randrange(12)
        if kind == 0:
            out.append(f"&#{ord(c)};")
        elif kind == 1:
            out.append(f"&#x{ord(c):X};")
        elif kind == 2 and c != "]":
            out.append(f"<![CDATA[{c}]]>")
        elif kind == 3:
            out.append("<!-- > <v>8</v> ' -->" + {"&": "&amp;", "<": "&lt;", ">": "&gt;"}.get(c, c))
        elif c == "\n" and kind == 4:
            out.append("\r\n")
        else:
            out.append({"&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;"}.get(c, c))
    return "".join(out)


def attributes(r, pairs, more=40):
    # With "more", some that nobody knows; openpyxl drops an element of the styles for one.
    pairs = [(k, str(v).replace("&", "&amp;").replace('"', "&quot;").replace("<", "&lt;")) for k, v in pairs if v is not None]
    if more and r.randrange(8) == 0:
        pairs += [(f"x{i}", "/>") for i in range(r.randrange(more))]
    r.shuffle(pairs)
    return "".join(r.choice([" ", "\n", "  "]) + k + r.choice(["=", "=", " = ", "\n="]) + f'"{v}"' for k, v in pairs)


def sheet(r, p, strings, styles):
    rows = []
    numbers = list(range(1, 30))
    r.shuffle(numbers)
    if r.randrange(3):
        numbers.sort()
    for n in numbers[: r.randrange(12)]:
        # A row can come in two parts, but not with one cell in both: which counts is open.
        both = 1 + (r.randrange(10) == 0)
        for half in range(both):
            columns = [c for c in sorted(r.sample(range(1, r.choice([5, 60])), r.randrange(5))) if c % both == half]
            if r.randrange(4) == 0:
                r.shuffle(columns)
            cells = []
            for col in columns:
                ref, style = f"{get_column_letter(col)}{n}", r.randrange(styles) if r.randrange(2) else None
                kind = r.randrange(7)
                if kind == 0 and strings:
                    t, inside = "s", f"<{p}v>{r.randrange(strings)}</{p}v>"
                elif kind == 1:
                    t, inside = "inlineStr", f"<{p}is><{p}t xml:space='preserve'>{written(r, text(r))}</{p}t></{p}is>"
                elif kind == 2:
                    t, inside = "str", f"<{p}f>1</{p}f><{p}v>{written(r, text(r).strip() or 'x')}</{p}v>"
                elif kind == 3:
                    t, inside = "b", f"<{p}v>{r.randrange(2)}</{p}v>"
                elif kind == 4:
                    t, inside = None, ""
                else:
                    t, inside = r.choice([None, "n"]), f"<{p}v>{r.choice([r.randrange(1, 60), r.randrange(61, 90000), r.randrange(61 * 24, 90000 * 24) / 24])}</{p}v>"
                cells.append(f"<{p}c{attributes(r, [('r', ref), ('s', style), ('t', t)])}" + (f">{inside}</{p}c>" if inside or r.randrange(2) else "/>"))
            named = n if r.randrange(9) or not cells else None
            rows.append(f"<{p}row{attributes(r, [('r', named), ('spans', '1:5')])}>{''.join(cells)}</{p}row>")
    return f"<{p}sheetData>{''.join(rows)}</{p}sheetData>"


def part(r, name, p, inside):
    space = f'xmlns:{p[:-1]}="{MAIN}"' if p else f'xmlns="{MAIN}"'
    body = f'<{p}{name} {space} xmlns:r="{REL}">{inside}</{p}{name}>'
    if r.randrange(6) == 0:
        return ('<?xml version="1.0" encoding="UTF-16"?>' + body).encode("utf-16")
    return (r.choice(["", '<?xml version="1.0" encoding="UTF-8"?>\r\n', "\ufeff"]) + body).encode()


def make(r, path):
    p = r.choice(["", "", "x:"])
    strings, sheets = r.randrange(6), r.randrange(1, 4)
    # openpyxl knows the styles only under this name.
    ss_name, st_name = r.choice(["sharedStrings.xml", "strings/a.xml"]), "styles.xml"
    ids = [0, 14, 20, 22] + list(FORMATS)
    with zipfile.ZipFile(path, "w", r.choice([zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED])) as z:
        overrides = [("workbook.xml", "sheet.main"), (ss_name, "sharedStrings"), (st_name, "styles")]
        overrides += [(f"worksheets/sheet{i}.xml", "worksheet") for i in range(sheets)]
        z.writestr("[Content_Types].xml", f'<Types xmlns="{PKG}/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                   + "".join(f'<Override PartName="/xl/{n}" ContentType="{TYPE}{t}+xml"/>' for n, t in overrides) + "</Types>")
        z.writestr("_rels/.rels", f'<Relationships xmlns="{PKG}/relationships"><Relationship Id="r1" Type="{REL}/officeDocument" Target="xl/workbook.xml"/></Relationships>')
        rels = [("s", "sharedStrings", ss_name), ("t", "styles", st_name)] + [(f"w{i}", "worksheet", f"worksheets/sheet{i}.xml") for i in range(sheets)]
        r.shuffle(rels)
        z.writestr("xl/_rels/workbook.xml.rels", f'<Relationships xmlns="{PKG}/relationships">'
                   + "".join(f"<Relationship{attributes(r, [('Id', i), ('Type', REL + '/' + t), ('Target', r.choice(['', '/xl/']) + n)], 0)}/>" for i, t, n in rels) + "</Relationships>")
        z.writestr("xl/workbook.xml", part(r, "workbook", p, f"<{p}workbookPr date1904=\"{r.choice([0, 0, 1])}\"/><{p}sheets>"
                   + "".join(f"<{p}sheet name=\"S{i} &amp;\" sheetId=\"{i + 1}\" r:id=\"w{i}\"/>" for i in range(sheets)) + f"</{p}sheets>"))
        z.writestr("xl/" + ss_name, part(r, "sst", p, "".join(f"<{p}si><{p}t xml:space='preserve'>{written(r, text(r))}</{p}t></{p}si>" for _ in range(strings))))
        z.writestr("xl/" + st_name, part(r, "styleSheet", p, f"<{p}numFmts>" + "".join(f"<{p}numFmt{attributes(r, [('numFmtId', i), ('formatCode', c)], 0)}/>" for i, c in FORMATS.items())
                   + f"</{p}numFmts><{p}cellXfs>" + "".join(f'<{p}xf numFmtId="{i}"/>' for i in ids) + f"</{p}cellXfs>"))
        for i in range(sheets):
            z.writestr(f"xl/worksheets/sheet{i}.xml", part(r, "worksheet", p, sheet(r, p, strings, len(ids))))


def same(value, ours):
    """Whether `ours`, a string or None, is what openpyxl has as `value`."""
    if value is None or ours is None:
        return value is None and ours is None
    if isinstance(value, bool):
        return ours == str(value).lower()
    if isinstance(value, datetime.datetime):
        # A serial below 1 is a time here, and openpyxl gives it a day.
        other = datetime.datetime.fromisoformat(ours)
        return abs(other - value) < datetime.timedelta(milliseconds=2)
    if isinstance(value, datetime.time):
        return abs(datetime.timedelta(hours=value.hour, minutes=value.minute, seconds=value.second)
                   - (datetime.datetime.fromisoformat("2000-01-01T" + ours[-8:].rjust(8, "0")) - datetime.datetime(2000, 1, 1))) < datetime.timedelta(seconds=2)
    if isinstance(value, (int, float)):
        return float(ours) == value
    return ours == value


def difference(program, path):
    p = subprocess.run([program, path], capture_output=True, timeout=60)
    if p.returncode != 0:
        return f"exit {p.returncode}: {p.stderr.decode()[-300:]}"
    ours = json.loads(p.stdout)["sheets"]
    book = openpyxl.load_workbook(path, data_only=True)
    if [s["name"] for s in ours] != book.sheetnames:
        return f"sheets {[s['name'] for s in ours]} against {book.sheetnames}"
    for s, ws in zip(ours, book.worksheets):
        rows = s["rows"]
        height, width = max(len(rows), ws.max_row), max([ws.max_column] + [len(x) for x in rows])
        for y in range(height):
            for x in range(width):
                mine = rows[y][x] if y < len(rows) and x < len(rows[y]) else None
                cell = ws.cell(y + 1, x + 1)
                if not same(cell.value, mine):
                    return f"{s['name']}!{cell.coordinate}: {mine!r} against {cell.value!r}"
    return None


def main():
    program, seconds = sys.argv[1], float(sys.argv[2])
    seed = int(sys.argv[3]) if len(sys.argv) > 3 else 1
    path = os.path.join(tempfile.mkdtemp(), "book.xlsx")
    start, n = time.monotonic(), 0
    while time.monotonic() - start < seconds:
        make(random.Random(seed + n), path)
        wrong = difference(program, path)
        if wrong:
            sys.exit(f"seed {seed + n}, {path}: {wrong}")
        n += 1
    print(f"{n} workbooks from seed {seed}, all the same")


if __name__ == "__main__":
    main()
