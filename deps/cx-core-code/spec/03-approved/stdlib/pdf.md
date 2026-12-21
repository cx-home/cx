# `cx-stdlib/pdf` — reading the text of a PDF, and writing one

```cx
[module-meta name=pdf ring=1 tier=A status=current]
```

**Status:** Current — created for cx-private#1833 (split from #1813 §10,
gap-042, mirrors cx-home/cx-examples#42): "text (and per-page) extraction
from PDF, in the stdlib or a platform module". The placement is the wave-2
writer's recommendation (a), taken under STREAM-1 as the long-term-best
reading: a Ring-1 module of cx-core-code, pure — ingestion is the common
case and the parser needs no effect.

Normative reference for the `cx-stdlib/pdf` sub-package.

---

## §1. Scope

`cx-stdlib/pdf` reads the text of a PDF document — what Python programs
reach pypdf or pdfminer for on document ingestion. It is pure and takes no
capability: its operand is the document's bytes, read first with
`[$io:read-file-bytes]` (which carries the `read` grant). Since cx-private#748
it also WRITES documents (§7): a pure, deterministic two-stage generator —
`layout` (a document onto pages) and `write` (pages to PDF bytes). It does not
fill forms, embed fonts, or render to pixels.

## §2. Reading model

**Objects.** The reader does not trust the cross-reference table (an
offset table a rewriter often leaves stale). It scans the file for its
indirect objects `N G obj … endobj` in file order; a later definition of a
number replaces an earlier one (the incremental-update reading). The members
of every object stream (`/Type /ObjStm`) fill the numbers no direct
definition gave. A stream's body runs to its `endstream` keyword: a direct
`/Length` that lands on the keyword is taken, otherwise the keyword is
searched for, so a `/Length` that is a reference, or wrong, never misreads a
body.

**Pages.** The catalog is the last trailer's (or cross-reference stream's)
`/Root`, else the object whose `/Type` is `/Catalog`. The pages are the
leaves of its page tree, in tree order; a page inherits `/Resources` from
its ancestors. A document whose tree reaches no page has its `/Type /Page`
objects read in object-number order; one with none at all refuses
(`CXER7200`) — unless an object stream did not decode, whose refusal
(`CXER7202` for its filter, `CXER7200` for a body that does not decode) is
the answer, since its members may be the catalog and the pages
(cx-private#1850). A page tree nesting deeper than 64 levels refuses
`CXER7200`, never a partial page list (cx-private#1851; RULED: STREAM-1).

**Streams.** A content stream is decoded through its `/Filter` chain:
`FlateDecode`, `LZWDecode`, `ASCIIHexDecode`, `ASCII85Decode` and
`RunLengthDecode` are read; any other filter on a stream the reader needs
refuses `CXER7202`. A stream that decodes past 256 MiB refuses `CXER7200`.

**Text.** A page's text is what its content streams show — the operators
`Tj`, `TJ`, `'` and `"` — decoded through the font in force (`Tf`): its
`/ToUnicode` CMap when it carries one (`bfchar`, `bfrange`, one- and
two-byte codespaces), else its encoding — `/WinAnsiEncoding`,
`/MacRomanEncoding`, the Type 1 `StandardEncoding` default, a
`/Differences` array of glyph names (the Latin glyph list, `uniXXXX` and
`uXXXX` names). A composite (`/Type0`) font with no `/ToUnicode` reads its
two-byte codes as UCS-2. Lines break where the text moves to a new line
(`Td`/`TD` with a vertical move, `T*`, `'`, `"`, a `Tm` to another
baseline); a horizontal move, a `TJ` gap wider than 200 thousandths of an
em, or a new text object on the same line is one space. Each page's lines
are trimmed of trailing blanks and the page of leading and trailing blank
lines. Inline images (`BI … ID … EI`) are skipped.

**Encryption.** A document whose trailer names `/Encrypt` refuses
`CXER7201`: it is never decrypted, and never read as if it were plaintext.

## §3. Verbs

| Verb | Answers |
|---|---|
| `[$pdf:text DOC]` | the text of every page, in page order, the pages joined by `\n` |
| `[$pdf:pages DOC]` | a sequence holding the text of each page, in page order |
| `[$pdf:page-count DOC]` | the number of pages (the page tree's leaves) |
| `[$pdf:info DOC]` | the document information dictionary (`/Info`: Title, Author, Subject, Keywords, Creator, Producer, CreationDate, ModDate, …) as a map of strings — a text string decoded from UTF-16BE behind its byte-order mark, UTF-8 behind its mark, else PDFDocEncoding; an empty map when the document carries none |

`DOC` is a `bytes` or `string` scalar (a string is read as its UTF-8
bytes); any other kind refuses `CXER0100`.

```cx
[?lib 'cx-stdlib/pdf']
[?lib 'cx-stdlib/io']
[?let [= $doc [$io:read-file-bytes 'report.pdf']]
  ([$pdf:page-count $doc], [$pdf:info $doc]/Title, [$first [$pdf:pages $doc]])]
```

## §4. Purity

Every verb is `pure`: the same bytes answer the same text, and no verb
reads a file, the clock or the network.

## §5. Errors

This module's band is **`CXER7200–CXER7209`** (governance.md §9.6), a
ten-block beside `cx-stdlib/set`'s `CXER7100–7109`.

| Condition | Error |
|---|---|
| The input does not read as a PDF — no `%PDF-` header in its first 1024 bytes, no page tree and no `/Type /Page` object, a page tree nesting deeper than 64 levels, a stream with no `endstream`, a `FlateDecode`/`ASCII85Decode`/`LZWDecode` body that does not decode, a stream decoding past 256 MiB | `CXER7200` `E_PDF_MALFORMED` |
| The document is encrypted (`/Encrypt` in a trailer) | `CXER7201` `E_PDF_ENCRYPTED` |
| A stream the reader needs is encoded by a filter outside Flate, LZW, ASCIIHex, ASCII85 and RunLength — an object stream among them when no page is reached without it | `CXER7202` `E_PDF_UNSUPPORTED_FILTER` |
| A layout or document `layout` / `write` cannot read: an unknown element, a font outside the standard twelve, a non-numeric coordinate, inline markup in a paragraph, a page size other than `a4` / `letter` (§7) | `CXER7203` `E_PDF_LAYOUT_INVALID` |
| Text outside the standard fonts' printable ASCII (§7.4) | `CXER7204` `E_PDF_UNENCODABLE` |
| An operand that is not a `bytes` or `string` scalar | `CXER0100` (the operand-kind fault) |

`CXER7205–CXER7209` are reserved.

## §6. Conformance

`conformance/stdlib/pdf.cxd` (pdf-001 is the letter's gap-042 case, RS-38).

## §7. Writing a PDF (cx-private#748; RULED: STREAM-1)

**The constraint that decides the design is determinism** (#748): a CX value
has a canonical, content-addressed identity, so the same input must yield the
same bytes — or a rendered report is not a stable value, cannot be cached by
the pure-function cache, and changes on every run. Most generators stamp a
`CreationDate`, a random file `/ID` and random font-subset tags; this one
stamps none of them. **The back end is the long-term reading of #748's
option (b): native, pure, deterministic by construction** — no subprocess, no
grant, no C library; the font question it raises is answered by scope
(§7.4), not by a half-done embedding.

**Two separable stages**, so the back end is never load-bearing:

### §7.1 `layout` — a document onto pages

`[$pdf:layout [doc page-size=a4|letter margin=72 font=helvetica size=11
title=? author=? BLOCK…]]` answers a `[pdf-layout [info …]? [page width=
height= [text x= y= font= size= "…"] [line …]…]…]` value — an ORDINARY CX
document: content-addressed, diffable, queryable, fixture-testable with no
renderer present. A BLOCK is `[h1 "…"]`, `[h2 "…"]`, `[h3 "…"]` (the bold
face of the document font at 2×, 1.5×, 1.2× its size), `[p "…"]`, `[hr]` (a
rule across the text width) or `[page-break]`. Text is wrapped greedily at
spaces by the font's own metrics (§7.4) to the width between the margins —
a word wider than the line keeps its own line, never split or dropped —
at a line height of 1.2× the size, with half a line after each block; a
page breaks when the next line would cross the bottom margin. The first
`[h1]` is the document title unless `title=` names one. Inline markup inside
a block, and any other element, refuse `CXER7203` — never flattened
(`pdf-layout-refuse-inline`, `pdf-layout-refuse-element`).

### §7.2 `write` — a layout as PDF bytes

`[$pdf:write LAYOUT]` answers the bytes of a PDF 1.4 file. A `[page width=
height=]` (points; default A4) holds `[text x= y= font= size= "…"]` (a run
at a baseline, default `helvetica` 12), `[line x1= y1= x2= y2= width=]` and
`[rect x= y= w= h= fill=true|false stroke=true|false gray=0–1]`; an `[info
title= author= subject= keywords=]` becomes the information dictionary,
`Producer (cx-stdlib/pdf)` added. The file reads back through §3: the text
written is the text `[$pdf:text]` answers (`pdf-write-001-round-trip`,
`pdf-layout-002-round-trip`).

### §7.3 Determinism

The same layout yields the same bytes: no dates, no `/ID`, no subset tags,
objects in one fixed order (catalog, page tree, the fonts in first-use order,
each page and its content stream, the information dictionary), numbers with at
most two decimals and never an exponent, streams uncompressed. Pinned by a
digest (`pdf-write-002-deterministic`).

### §7.4 Fonts and text

The fonts are the twelve Latin standard Type 1 fonts every reader carries —
`helvetica`, `helvetica-bold`, `helvetica-oblique`, `helvetica-boldoblique`,
`times-roman`, `times-bold`, `times-italic`, `times-bolditalic`, `courier`,
`courier-bold`, `courier-oblique`, `courier-boldoblique` — referenced by name
under WinAnsiEncoding and never embedded (so the output is small and
byte-stable). Their text is **printable ASCII** (U+0020–U+007E); any other
character refuses `CXER7204` naming it, rather than showing a wrong glyph.
`[$pdf:text-width TEXT FONT SIZE]` answers a run's width in points by the
same metrics layout wraps with (`pdf-text-width-001`). **Not claimed:**
embedding, subsetting and shaping fonts for other characters and scripts —
the whole-phase commitment #748 names, which this scope deliberately does
not half-do.

### §7.5 Purity and errors

`layout`, `write` and `text-width` are pure. A layout they cannot read refuses
`CXER7203`, unencodable text `CXER7204` (§5).
