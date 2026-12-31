# Intl

`Intl` (ECMA-402) has `Collator`, `DateTimeFormat`, `DisplayNames`, `ListFormat`, `Locale`,
`NumberFormat`, `PluralRules`, `RelativeTimeFormat` and `Segmenter`, and the `toLocale*` methods
and `localeCompare` use them. Its data is English:

- Locales are `en`, `en-US` and `en-GB`. Any other well-formed locale gives `en-US`, never an
  error, and `resolvedOptions()` and `supportedLocalesOf()` say so. The keywords `hc`, `kn` and
  `kf` of a tag such as `en-US-u-hc-h23` are followed.
- Dates use the Gregorian calendar, numbers the digits 0 to 9.
- Named time zones follow the rule now in force in the IANA database (2026f) for all dates, so
  a date before a zone's last change of rules can be off by an hour. Local time comes from the
  host. `tools/gen_zones.py` writes the table.
- `Collator` orders by letters, then accents, then capitals; beyond Latin letters it goes by
  code point, not by the Unicode collation tables.
- `Segmenter` follows UAX #29 without dictionaries: Chinese and Japanese words come out letter
  by letter.
- Names of languages, regions, scripts and currencies are there for the common ones; others
  give their code.

`src/intl/anchors.txt` holds what ICU 79 answers to some 330 expressions, written by
`tools/intl.js`; the tests compare the engine with it.
