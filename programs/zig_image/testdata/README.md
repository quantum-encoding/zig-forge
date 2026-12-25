# Test files

Made by `tools/make_testdata.py` from the sources below. `manifest.txt` has each file's SHA-256 and
the hashes of the frames that the *other* decoder named there gives; `encoded.txt` has the hashes
of cjpeg's files, and of our own PNG and WebP files after Pillow and dwebp read them back exactly
(those only show change). `icc/*.rgb` is Little CMS's output.

| Folder | From | Licence |
|---|---|---|
| `pngsuite` | <http://www.schaik.com/pngsuite/PngSuite-2017jul19.tgz>, SHA-256 `0294b244c95a8342c01b00010cf34abdcabc7c6a34fd0fe1bd963917537bfdc8` | free to use, copy, modify and distribute (Willem van Schaik) |
| `apng` | Pillow 2e84efa3, `Tests/images/apng` | MIT-CMU |
| `webp` | libwebp-test-data 06ddd96e; `r*`, `s*`, `z*` made by `tools/gen_files.py` with libwebp 7dbad401 | BSD-3-Clause |
| `avif` | libavif 5fe987bb, `tests/data`; the rest made by `tools/gen_files.py` with its avifenc | BSD-2-Clause |
| `jpeg`, `gif`, `orientation` | made by `tools/gen_files.py` with cjpeg (libjpeg-turbo a09e1684), ImageMagick, gifsicle and Pillow; the photograph is libjpeg-turbo's `testimages/testorig.ppm` | IJG and BSD-3-Clause |
| `icc` | <https://github.com/saucecontrol/Compact-ICC-Profiles> bdd84663 | CC0 |
