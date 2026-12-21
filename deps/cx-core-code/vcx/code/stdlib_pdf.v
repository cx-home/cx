@[has_globals]
module code

import cx
import compress.deflate
import strconv

// stdlib_pdf.v — native primitives backing the cx-stdlib/pdf module
// (spec/03-approved/stdlib/pdf.md; cx-private#1833, split from #1813 §10,
// gap-042, cx-home/cx-examples#42; RULED: STREAM-1). Text extraction from a
// PDF byte string: pure, no I/O — a file is read with [$io:read-file-bytes] first.
//
// Reading model (pdf.md §2). The reader does not trust the cross-reference
// table: it scans the file for its indirect objects (`N G obj … endobj`) in
// file order, a later definition of a number replacing an earlier one (the
// incremental-update reading), and reads the members of every object stream
// (/Type /ObjStm) a direct definition does not already give. The catalog is
// the trailer's (or a cross-reference stream's) /Root, else the one object
// whose /Type is /Catalog; the pages are the leaves of its page tree, in tree
// order, each inheriting /Resources from its ancestors. A page's text is its
// content streams' text-showing operators (Tj, TJ, ', ") decoded through the
// font in force: its /ToUnicode CMap when it has one, else its encoding
// (WinAnsi, MacRoman, Standard, a /Differences array of glyph names).
//
// Refusals (pdf.md §5, band CXER7200–CXER7209): a document that does not
// read as a PDF (no header, no page tree, a structure the reader cannot
// parse) is CXER7200 E_PDF_MALFORMED; an encrypted document CXER7201
// E_PDF_ENCRYPTED (never decrypted, never read as plaintext); a content
// stream compressed by a filter outside Flate, LZW, ASCIIHex, ASCII85 and
// RunLength CXER7202 E_PDF_UNSUPPORTED_FILTER. The operand of every verb is
// a bytes or string scalar (a string is read as its UTF-8 bytes); any other
// kind is the operand-kind fault CXER0100.

const pdf_err_malformed = 'cx-err:CXER7200'
const pdf_err_encrypted = 'cx-err:CXER7201'
const pdf_err_unsupported = 'cx-err:CXER7202'

// Guards: nesting of arrays/dicts, page-tree depth, references followed in a
// chain, and the decoded size of one stream (a decompression bomb refuses).
const pdf_max_depth = 128
const pdf_max_tree_depth = 64
const pdf_max_ref_chain = 32
const pdf_max_stream_bytes = 256 * 1024 * 1024

// ── the object model ────────────────────────────────────────────────────────

struct PdfNull {}

struct PdfBool {
	v bool
}

struct PdfNum {
	v f64
}

struct PdfStr {
	v []u8
}

struct PdfName {
	v string
}

struct PdfOp {
	v string
}

struct PdfArr {
	items []PdfObj
}

struct PdfDict {
	keys []string
	vals []PdfObj
}

struct PdfRef {
	num int
	gen int
}

struct PdfStream {
	dict PdfDict
	raw  []u8
}

type PdfObj = PdfArr
	| PdfBool
	| PdfDict
	| PdfName
	| PdfNull
	| PdfNum
	| PdfOp
	| PdfRef
	| PdfStr
	| PdfStream

fn (d PdfDict) get(k string) ?PdfObj {
	for i, key in d.keys {
		if key == k {
			return d.vals[i]
		}
	}
	return none
}

// ── the lexer / object parser ──────────────────────────────────────────────

struct PdfLex {
	b []u8
mut:
	pos int
}

@[inline]
fn pdf_is_ws(c u8) bool {
	return c == 0 || c == 9 || c == 10 || c == 12 || c == 13 || c == 32
}

@[inline]
fn pdf_is_delim(c u8) bool {
	return c == `(` || c == `)` || c == `<` || c == `>` || c == `[` || c == `]` || c == `{`
		|| c == `}` || c == `/` || c == `%`
}

@[inline]
fn pdf_is_regular(c u8) bool {
	return !pdf_is_ws(c) && !pdf_is_delim(c)
}

fn (mut l PdfLex) skip_ws() {
	for l.pos < l.b.len {
		c := l.b[l.pos]
		if pdf_is_ws(c) {
			l.pos++
		} else if c == `%` {
			for l.pos < l.b.len && l.b[l.pos] != 10 && l.b[l.pos] != 13 {
				l.pos++
			}
		} else {
			break
		}
	}
}

fn (l PdfLex) at_keyword(kw string) bool {
	if l.pos + kw.len > l.b.len {
		return false
	}
	for i in 0 .. kw.len {
		if l.b[l.pos + i] != kw[i] {
			return false
		}
	}
	end := l.pos + kw.len
	return end >= l.b.len || !pdf_is_regular(l.b[end])
}

fn pdf_hexval(c u8) int {
	if c >= `0` && c <= `9` {
		return int(c - `0`)
	}
	if c >= `a` && c <= `f` {
		return int(c - `a`) + 10
	}
	if c >= `A` && c <= `F` {
		return int(c - `A`) + 10
	}
	return -1
}

fn (mut l PdfLex) read_name() string {
	l.pos++ // '/'
	mut out := []u8{}
	for l.pos < l.b.len && pdf_is_regular(l.b[l.pos]) {
		c := l.b[l.pos]
		if c == `#` && l.pos + 2 < l.b.len {
			h1 := pdf_hexval(l.b[l.pos + 1])
			h2 := pdf_hexval(l.b[l.pos + 2])
			if h1 >= 0 && h2 >= 0 {
				out << u8(h1 * 16 + h2)
				l.pos += 3
				continue
			}
		}
		out << c
		l.pos++
	}
	return out.bytestr()
}

fn (mut l PdfLex) read_literal_string() ![]u8 {
	l.pos++ // '('
	mut out := []u8{}
	mut depth := 1
	for l.pos < l.b.len {
		c := l.b[l.pos]
		l.pos++
		if c == `\\` {
			if l.pos >= l.b.len {
				break
			}
			e := l.b[l.pos]
			l.pos++
			match e {
				`n` { out << 10 }
				`r` { out << 13 }
				`t` { out << 9 }
				`b` { out << 8 }
				`f` { out << 12 }
				`(` { out << `(` }
				`)` { out << `)` }
				`\\` { out << `\\` }
				13 {
					if l.pos < l.b.len && l.b[l.pos] == 10 {
						l.pos++
					}
				}
				10 {}
				else {
					if e >= `0` && e <= `7` {
						mut v := int(e - `0`)
						for _ in 0 .. 2 {
							if l.pos < l.b.len && l.b[l.pos] >= `0` && l.b[l.pos] <= `7` {
								v = v * 8 + int(l.b[l.pos] - `0`)
								l.pos++
							}
						}
						out << u8(v & 0xff)
					} else {
						out << e
					}
				}
			}
			continue
		}
		if c == `(` {
			depth++
		} else if c == `)` {
			depth--
			if depth == 0 {
				return out
			}
		}
		out << c
	}
	return error('an unterminated literal string')
}

fn (mut l PdfLex) read_hex_string() ![]u8 {
	l.pos++ // '<'
	mut out := []u8{}
	mut hi := -1
	for l.pos < l.b.len {
		c := l.b[l.pos]
		l.pos++
		if c == `>` {
			if hi >= 0 {
				out << u8(hi * 16)
			}
			return out
		}
		v := pdf_hexval(c)
		if v < 0 {
			continue
		}
		if hi < 0 {
			hi = v
		} else {
			out << u8(hi * 16 + v)
			hi = -1
		}
	}
	return error('an unterminated hex string')
}

// read_number reads an integer or real at the cursor; ok=false when the
// cursor is not on a number.
fn (mut l PdfLex) read_number() (f64, bool, bool) {
	start := l.pos
	mut i := l.pos
	if i < l.b.len && (l.b[i] == `+` || l.b[i] == `-`) {
		i++
	}
	mut digits := 0
	mut is_int := true
	for i < l.b.len && ((l.b[i] >= `0` && l.b[i] <= `9`) || l.b[i] == `.`) {
		if l.b[i] == `.` {
			is_int = false
		} else {
			digits++
		}
		i++
	}
	if digits == 0 {
		return 0, false, false
	}
	txt := l.b[start..i].bytestr()
	l.pos = i
	v := strconv.atof64(txt) or { 0.0 }
	return v, is_int, true
}

// try_ref reads `G R` after an integer already read as num; it restores the
// cursor when the text is not a reference.
fn (mut l PdfLex) try_ref(num f64) ?PdfRef {
	save := l.pos
	l.skip_ws()
	g, gint, ok := l.read_number()
	if ok && gint && g >= 0 {
		l.skip_ws()
		if l.at_keyword('R') {
			l.pos++
			return PdfRef{
				num: int(num)
				gen: int(g)
			}
		}
	}
	l.pos = save
	return none
}

fn (mut l PdfLex) parse_obj(depth int) !PdfObj {
	if depth > pdf_max_depth {
		return error('objects nested past ${pdf_max_depth} levels')
	}
	l.skip_ws()
	if l.pos >= l.b.len {
		return error('the input ends inside an object')
	}
	c := l.b[l.pos]
	if c == `/` {
		return PdfName{
			v: l.read_name()
		}
	}
	if c == `(` {
		return PdfStr{
			v: l.read_literal_string()!
		}
	}
	if c == `<` {
		if l.pos + 1 < l.b.len && l.b[l.pos + 1] == `<` {
			l.pos += 2
			d := l.parse_dict_body(depth)!
			return l.maybe_stream(d)
		}
		return PdfStr{
			v: l.read_hex_string()!
		}
	}
	if c == `[` {
		l.pos++
		mut items := []PdfObj{}
		for {
			l.skip_ws()
			if l.pos >= l.b.len {
				return error('an unterminated array')
			}
			if l.b[l.pos] == `]` {
				l.pos++
				break
			}
			items << l.parse_obj(depth + 1)!
		}
		return PdfArr{
			items: items
		}
	}
	if (c >= `0` && c <= `9`) || c == `+` || c == `-` || c == `.` {
		v, is_int, ok := l.read_number()
		if ok {
			if is_int && v >= 0 {
				if r := l.try_ref(v) {
					return r
				}
			}
			return PdfNum{
				v: v
			}
		}
	}
	if c == `)` || c == `>` || c == `]` || c == `}` || c == `{` {
		l.pos++
		return PdfOp{
			v: [c].bytestr()
		}
	}
	start := l.pos
	for l.pos < l.b.len && pdf_is_regular(l.b[l.pos]) {
		l.pos++
	}
	if l.pos == start {
		l.pos++
	}
	kw := l.b[start..l.pos].bytestr()
	return match kw {
		'true' { PdfObj(PdfBool{
			v: true
		}) }
		'false' { PdfObj(PdfBool{
			v: false
		}) }
		'null' { PdfObj(PdfNull{}) }
		else { PdfObj(PdfOp{
			v: kw
		}) }
	}
}

fn (mut l PdfLex) parse_dict_body(depth int) !PdfDict {
	mut keys := []string{}
	mut vals := []PdfObj{}
	for {
		l.skip_ws()
		if l.pos >= l.b.len {
			return error('an unterminated dictionary')
		}
		if l.b[l.pos] == `>` {
			l.pos++
			if l.pos < l.b.len && l.b[l.pos] == `>` {
				l.pos++
			}
			break
		}
		if l.b[l.pos] != `/` {
			// a malformed key: skip one token rather than loop
			_ := l.parse_obj(depth + 1)!
			continue
		}
		k := l.read_name()
		v := l.parse_obj(depth + 1)!
		keys << k
		vals << v
	}
	return PdfDict{
		keys: keys
		vals: vals
	}
}

// maybe_stream reads the stream body that follows a dictionary, when the
// `stream` keyword does. The body runs to the `endstream` keyword: a direct
// /Length that lands on it is taken; otherwise the keyword is searched for
// (a /Length that is a reference, or wrong, never misreads the body).
fn (mut l PdfLex) maybe_stream(d PdfDict) !PdfObj {
	save := l.pos
	l.skip_ws_no_comment()
	if !l.at_keyword('stream') {
		l.pos = save
		return d
	}
	l.pos += 6
	if l.pos < l.b.len && l.b[l.pos] == 13 {
		l.pos++
	}
	if l.pos < l.b.len && l.b[l.pos] == 10 {
		l.pos++
	}
	start := l.pos
	if ln := d.get('Length') {
		if ln is PdfNum {
			n := int(ln.v)
			if n >= 0 && start + n <= l.b.len {
				mut q := PdfLex{
					b:   l.b
					pos: start + n
				}
				q.skip_ws_no_comment()
				if q.at_keyword('endstream') {
					l.pos = q.pos + 9
					return PdfStream{
						dict: d
						raw:  l.b[start..start + n]
					}
				}
			}
		}
	}
	idx := pdf_find(l.b, 'endstream'.bytes(), start) or {
		return error('a stream with no endstream')
	}
	mut end := idx
	if end > start && l.b[end - 1] == 10 {
		end--
	}
	if end > start && l.b[end - 1] == 13 {
		end--
	}
	l.pos = idx + 9
	return PdfStream{
		dict: d
		raw:  l.b[start..end]
	}
}

fn (mut l PdfLex) skip_ws_no_comment() {
	for l.pos < l.b.len && pdf_is_ws(l.b[l.pos]) {
		l.pos++
	}
}

fn pdf_find(b []u8, pat []u8, from int) ?int {
	if pat.len == 0 {
		return from
	}
	mut i := from
	for i + pat.len <= b.len {
		if b[i] == pat[0] {
			mut ok := true
			for j in 1 .. pat.len {
				if b[i + j] != pat[j] {
					ok = false
					break
				}
			}
			if ok {
				return i
			}
		}
		i++
	}
	return none
}

// ── the document ───────────────────────────────────────────────────────────

struct PdfDoc {
mut:
	objs     map[int]PdfObj
	trailers []PdfDict
	// cx-private#1850: the first object stream that did not decode (its
	// `code|message`), answered when the objects the reader needs are found
	// missing — the members it would have given may be the catalog or pages.
	objstm_err string
}

// pdf_scan reads every indirect object `N G obj` in file order.
fn pdf_scan(b []u8) !PdfDoc {
	mut head := -1
	lim := if b.len < 1024 { b.len } else { 1024 }
	if i := pdf_find(b[..lim], '%PDF-'.bytes(), 0) {
		head = i
	}
	if head < 0 {
		return error('${pdf_err_malformed}|pdf: the input does not start with a %PDF- header — not a PDF document')
	}
	mut doc := PdfDoc{}
	mut objstms := []PdfStream{}
	mut i := head
	for i < b.len {
		// trailer dictionaries
		if b[i] == `t` && i + 7 <= b.len && b[i..i + 7].bytestr() == 'trailer'
			&& (i == 0 || !pdf_is_regular(b[i - 1])) {
			mut l := PdfLex{
				b:   b
				pos: i + 7
			}
			l.skip_ws()
			if l.pos + 1 < b.len && b[l.pos] == `<` && b[l.pos + 1] == `<` {
				l.pos += 2
				if d := l.parse_dict_body(0) {
					doc.trailers << d
					i = l.pos
					continue
				}
			}
			i += 7
			continue
		}
		if b[i] == `o` && i + 3 <= b.len && b[i + 1] == `b` && b[i + 2] == `j`
			&& (i + 3 == b.len || !pdf_is_regular(b[i + 3])) && i > 0 && pdf_is_ws(b[i - 1]) {
			num, gen_ok := pdf_obj_header(b, i)
			if gen_ok {
				mut l := PdfLex{
					b:   b
					pos: i + 3
				}
				if o := l.parse_obj(0) {
					doc.objs[num] = o
					if o is PdfStream {
						if t := o.dict.get('Type') {
							if t is PdfName && t.v == 'ObjStm' {
								objstms << o
							}
							if t is PdfName && t.v == 'XRef' {
								doc.trailers << o.dict
							}
						}
					}
					l.skip_ws()
					if l.at_keyword('endobj') {
						l.pos += 6
					}
					i = l.pos
					continue
				}
			}
		}
		i++
	}
	if pdf_is_encrypted(doc) {
		return error('${pdf_err_encrypted}|pdf: the document is encrypted (/Encrypt) — an encrypted PDF is not read')
	}
	// object streams: members fill numbers no direct definition gave
	for st in objstms {
		data := pdf_decode_stream(doc, st) or {
			if doc.objstm_err == '' {
				doc.objstm_err = err.msg()
			}
			continue
		}
		n := pdf_int(doc, st.dict.get('N') or { PdfObj(PdfNull{}) }) or { continue }
		first := pdf_int(doc, st.dict.get('First') or { PdfObj(PdfNull{}) }) or { continue }
		mut hl := PdfLex{
			b:   data
			pos: 0
		}
		mut nums := []int{}
		mut offs := []int{}
		for _ in 0 .. n {
			hl.skip_ws()
			a, _, ok1 := hl.read_number()
			hl.skip_ws()
			o, _, ok2 := hl.read_number()
			if !ok1 || !ok2 {
				break
			}
			nums << int(a)
			offs << int(o)
		}
		for k, num in nums {
			if num in doc.objs {
				continue
			}
			p := first + offs[k]
			if p < 0 || p >= data.len {
				continue
			}
			mut ol := PdfLex{
				b:   data
				pos: p
			}
			if o := ol.parse_obj(0) {
				doc.objs[num] = o
			}
		}
	}
	return doc
}

// pdf_obj_header reads the `N G` before the `obj` keyword at i.
fn pdf_obj_header(b []u8, i int) (int, bool) {
	mut j := i - 1
	for j >= 0 && pdf_is_ws(b[j]) {
		j--
	}
	gen_end := j + 1
	for j >= 0 && b[j] >= `0` && b[j] <= `9` {
		j--
	}
	if j + 1 == gen_end {
		return 0, false
	}
	if j < 0 || !pdf_is_ws(b[j]) {
		return 0, false
	}
	for j >= 0 && pdf_is_ws(b[j]) {
		j--
	}
	num_end := j + 1
	for j >= 0 && b[j] >= `0` && b[j] <= `9` {
		j--
	}
	if j + 1 == num_end {
		return 0, false
	}
	if j >= 0 && pdf_is_regular(b[j]) {
		return 0, false
	}
	num := b[j + 1..num_end].bytestr().int()
	return num, true
}

fn pdf_is_encrypted(doc PdfDoc) bool {
	for t in doc.trailers {
		if e := t.get('Encrypt') {
			if e !is PdfNull {
				return true
			}
		}
	}
	return false
}

// pdf_resolve follows references to the object they name.
fn pdf_resolve(doc PdfDoc, o PdfObj) PdfObj {
	mut cur := o
	for _ in 0 .. pdf_max_ref_chain {
		if cur is PdfRef {
			cur = doc.objs[cur.num] or { return PdfNull{} }
		} else {
			return cur
		}
	}
	return PdfNull{}
}

fn pdf_dict(doc PdfDoc, o PdfObj) ?PdfDict {
	r := pdf_resolve(doc, o)
	if r is PdfDict {
		return r
	}
	if r is PdfStream {
		return r.dict
	}
	return none
}

fn pdf_int(doc PdfDoc, o PdfObj) ?int {
	r := pdf_resolve(doc, o)
	if r is PdfNum {
		return int(r.v)
	}
	return none
}

fn pdf_name_of(doc PdfDoc, o PdfObj) ?string {
	r := pdf_resolve(doc, o)
	if r is PdfName {
		return r.v
	}
	return none
}

fn pdf_dict_type(d PdfDict) string {
	if t := d.get('Type') {
		if t is PdfName {
			return t.v
		}
	}
	return ''
}

// ── stream filters ─────────────────────────────────────────────────────────

fn pdf_decode_stream(doc PdfDoc, st PdfStream) ![]u8 {
	mut filters := []string{}
	if f := st.dict.get('Filter') {
		r := pdf_resolve(doc, f)
		if r is PdfName {
			filters << r.v
		} else if r is PdfArr {
			for it in r.items {
				if n := pdf_name_of(doc, it) {
					filters << n
				}
			}
		}
	}
	mut data := st.raw.clone()
	for f in filters {
		data = match f {
			'FlateDecode', 'Fl' { pdf_inflate(data)! }
			'ASCIIHexDecode', 'AHx' { pdf_ahx(data) }
			'ASCII85Decode', 'A85' { pdf_a85(data)! }
			'LZWDecode', 'LZW' { pdf_lzw(data)! }
			'RunLengthDecode', 'RL' { pdf_rle(data) }
			else { return error('${pdf_err_unsupported}|pdf: a stream is encoded with /${f}, which this reader does not decode (Flate, LZW, ASCIIHex, ASCII85 and RunLength are read)') }
		}
		if data.len > pdf_max_stream_bytes {
			return error('${pdf_err_malformed}|pdf: a stream decodes past ${pdf_max_stream_bytes} bytes')
		}
	}
	return data
}

fn pdf_inflate(data []u8) ![]u8 {
	if data.len >= 2 && (data[0] & 0x0f) == 8 && ((u32(data[0]) << 8) | u32(data[1])) % 31 == 0 {
		if r := deflate.decompress_raw_with_consumed(data[2..]) {
			return r.decoded.clone()
		}
	}
	r := deflate.decompress_raw_with_consumed(data) or {
		return error('${pdf_err_malformed}|pdf: a /FlateDecode stream does not inflate')
	}
	return r.decoded.clone()
}

fn pdf_ahx(data []u8) []u8 {
	mut out := []u8{}
	mut hi := -1
	for c in data {
		if c == `>` {
			break
		}
		v := pdf_hexval(c)
		if v < 0 {
			continue
		}
		if hi < 0 {
			hi = v
		} else {
			out << u8(hi * 16 + v)
			hi = -1
		}
	}
	if hi >= 0 {
		out << u8(hi * 16)
	}
	return out
}

fn pdf_a85(data []u8) ![]u8 {
	mut out := []u8{}
	mut grp := []u32{}
	mut i := 0
	if data.len >= 2 && data[0] == `<` && data[1] == `~` {
		i = 2
	}
	for i < data.len {
		c := data[i]
		i++
		if pdf_is_ws(c) {
			continue
		}
		if c == `~` {
			break
		}
		if c == `z` && grp.len == 0 {
			out << [u8(0), 0, 0, 0]
			continue
		}
		if c < `!` || c > `u` {
			return error('${pdf_err_malformed}|pdf: an /ASCII85Decode stream holds a byte outside its alphabet')
		}
		grp << u32(c - `!`)
		if grp.len == 5 {
			mut v := u64(0)
			for g in grp {
				v = v * 85 + u64(g)
			}
			out << [u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)]
			grp.clear()
		}
	}
	if grp.len > 1 {
		n := grp.len
		for grp.len < 5 {
			grp << 84
		}
		mut v := u64(0)
		for g in grp {
			v = v * 85 + u64(g)
		}
		bs := [u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)]
		out << bs[..n - 1]
	}
	return out
}

fn pdf_lzw(data []u8) ![]u8 {
	mut out := []u8{}
	mut table := [][]u8{}
	reset := fn (mut table [][]u8) {
		table.clear()
		for k in 0 .. 256 {
			table << [u8(k)]
		}
		table << []u8{} // 256 clear
		table << []u8{} // 257 eod
	}
	reset(mut table)
	mut width := 9
	mut bitbuf := u32(0)
	mut bits := 0
	mut prev := []u8{}
	mut i := 0
	for {
		for bits < width && i < data.len {
			bitbuf = (bitbuf << 8) | u32(data[i])
			bits += 8
			i++
		}
		if bits < width {
			break
		}
		ccode := int((bitbuf >> u32(bits - width)) & ((u32(1) << u32(width)) - 1))
		bits -= width
		if ccode == 256 {
			reset(mut table)
			width = 9
			prev = []u8{}
			continue
		}
		if ccode == 257 {
			break
		}
		mut entry := []u8{}
		if ccode < table.len {
			entry = table[ccode].clone()
		} else if ccode == table.len && prev.len > 0 {
			entry = prev.clone()
			entry << prev[0]
		} else {
			return error('${pdf_err_malformed}|pdf: an /LZWDecode stream names a ccode outside its table')
		}
		out << entry
		if prev.len > 0 {
			mut ne := prev.clone()
			ne << entry[0]
			table << ne
		}
		prev = entry.clone()
		if table.len + 1 >= (1 << width) && width < 12 {
			width++
		}
		if out.len > pdf_max_stream_bytes {
			return error('${pdf_err_malformed}|pdf: a stream decodes past ${pdf_max_stream_bytes} bytes')
		}
	}
	return out
}

fn pdf_rle(data []u8) []u8 {
	mut out := []u8{}
	mut i := 0
	for i < data.len {
		n := int(data[i])
		i++
		if n == 128 {
			break
		}
		if n < 128 {
			end := if i + n + 1 <= data.len { i + n + 1 } else { data.len }
			out << data[i..end]
			i = end
		} else if i < data.len {
			for _ in 0 .. 257 - n {
				out << data[i]
			}
			i++
		}
	}
	return out
}

// ── pages ──────────────────────────────────────────────────────────────────

struct PdfPage {
	dict      PdfDict
	resources PdfDict
}

fn pdf_catalog(doc PdfDoc) ?PdfDict {
	for k := doc.trailers.len - 1; k >= 0; k-- {
		if r := doc.trailers[k].get('Root') {
			if d := pdf_dict(doc, r) {
				return d
			}
		}
	}
	mut nums := doc.objs.keys()
	nums.sort()
	for n in nums {
		o := doc.objs[n] or { continue }
		if o is PdfDict && pdf_dict_type(o) == 'Catalog' {
			return o
		}
	}
	return none
}

fn pdf_pages(doc PdfDoc) ![]PdfPage {
	mut pages := []PdfPage{}
	if cat := pdf_catalog(doc) {
		if root := cat.get('Pages') {
			mut seen := map[int]bool{}
			pdf_walk(doc, root, PdfDict{}, 0, mut seen, mut pages)!
		}
	}
	if pages.len == 0 {
		// no page tree reached: every /Type /Page object, in number order
		mut nums := doc.objs.keys()
		nums.sort()
		for n in nums {
			o := doc.objs[n] or { continue }
			if o is PdfDict && pdf_dict_type(o) == 'Page' {
				res := pdf_dict(doc, o.get('Resources') or { PdfObj(PdfNull{}) }) or { PdfDict{} }
				pages << PdfPage{
					dict:      o
					resources: res
				}
			}
		}
	}
	if pages.len == 0 {
		// cx-private#1850 (pdf.md §2 Streams, §5): an object stream the
		// reader could not decode may hold the catalog and the pages — its
		// refusal (CXER7202 for a filter outside the five, CXER7200 for a
		// body that does not decode) is the answer, not "no page tree".
		if doc.objstm_err != '' {
			return error(doc.objstm_err)
		}
		return error('${pdf_err_malformed}|pdf: the document has no page tree and no /Type /Page object')
	}
	return pages
}

fn pdf_walk(doc PdfDoc, node PdfObj, inherited PdfDict, depth int, mut seen map[int]bool, mut pages []PdfPage) ! {
	// cx-private#1851 (pdf.md §2 Pages, §5): a page tree deeper than the
	// bound refuses — the guard defends against a hostile tree, but leaves
	// dropped below it would be a partial page list answered as the whole.
	if depth > pdf_max_tree_depth {
		return error('${pdf_err_malformed}|pdf: the page tree nests deeper than ${pdf_max_tree_depth} levels')
	}
	if node is PdfRef {
		if seen[node.num] {
			return
		}
		seen[node.num] = true
	}
	d := pdf_dict(doc, node) or { return }
	mut res := inherited
	if r := d.get('Resources') {
		if rd := pdf_dict(doc, r) {
			res = rd
		}
	}
	t := pdf_dict_type(d)
	kids := d.get('Kids') or { PdfObj(PdfNull{}) }
	kr := pdf_resolve(doc, kids)
	if t == 'Pages' || (t == '' && kr is PdfArr) {
		if kr is PdfArr {
			for k in kr.items {
				pdf_walk(doc, k, res, depth + 1, mut seen, mut pages)!
			}
		}
		return
	}
	pages << PdfPage{
		dict:      d
		resources: res
	}
}

fn pdf_page_content(doc PdfDoc, p PdfPage) ![]u8 {
	c := p.dict.get('Contents') or { return []u8{} }
	r := pdf_resolve(doc, c)
	mut out := []u8{}
	if r is PdfStream {
		out << pdf_decode_stream(doc, r)!
	} else if r is PdfArr {
		for it in r.items {
			s := pdf_resolve(doc, it)
			if s is PdfStream {
				out << pdf_decode_stream(doc, s)!
				out << 10
			}
		}
	}
	return out
}

// ── fonts ──────────────────────────────────────────────────────────────────

struct PdfFont {
mut:
	two_byte bool
	cmap     map[u32]string // ToUnicode
	has_cmap bool
	enc      []string // 256 entries for a simple font
}

fn pdf_load_font(doc PdfDoc, fo PdfObj) PdfFont {
	mut f := PdfFont{
		enc: pdf_base_encoding('StandardEncoding')
	}
	d := pdf_dict(doc, fo) or { return f }
	sub := pdf_name_of(doc, d.get('Subtype') or { PdfObj(PdfNull{}) }) or { '' }
	f.two_byte = sub == 'Type0'
	if sub == 'TrueType' {
		f.enc = pdf_base_encoding('WinAnsiEncoding')
	}
	base := pdf_name_of(doc, d.get('BaseFont') or { PdfObj(PdfNull{}) }) or { '' }
	if base.contains('Symbol') || base.contains('Dingbats') {
		f.enc = pdf_base_encoding('Latin1')
	}
	if e := d.get('Encoding') {
		er := pdf_resolve(doc, e)
		if er is PdfName {
			if !f.two_byte {
				f.enc = pdf_base_encoding(er.v)
			}
		} else if er is PdfDict {
			if be := er.get('BaseEncoding') {
				if bn := pdf_name_of(doc, be) {
					f.enc = pdf_base_encoding(bn)
				}
			}
			if df := er.get('Differences') {
				dr := pdf_resolve(doc, df)
				if dr is PdfArr {
					mut ccode := 0
					for it in dr.items {
						ir := pdf_resolve(doc, it)
						if ir is PdfNum {
							ccode = int(ir.v)
						} else if ir is PdfName {
							if ccode >= 0 && ccode < 256 {
								f.enc[ccode] = pdf_glyph_unicode(ir.v)
							}
							ccode++
						}
					}
				}
			}
		}
	}
	if tu := d.get('ToUnicode') {
		tr := pdf_resolve(doc, tu)
		if tr is PdfStream {
			if data := pdf_decode_stream(doc, tr) {
				pdf_parse_cmap(data, mut f)
			}
		}
	}
	return f
}

fn pdf_utf16be(b []u8) string {
	mut units := []u16{}
	mut i := 0
	for i + 1 < b.len {
		units << (u16(b[i]) << 8) | u16(b[i + 1])
		i += 2
	}
	mut out := []rune{}
	mut k := 0
	for k < units.len {
		u := units[k]
		if u >= 0xd800 && u <= 0xdbff && k + 1 < units.len {
			lo := units[k + 1]
			if lo >= 0xdc00 && lo <= 0xdfff {
				out << rune(0x10000 + ((u32(u) - 0xd800) << 10) + (u32(lo) - 0xdc00))
				k += 2
				continue
			}
		}
		out << rune(u)
		k++
	}
	return out.string()
}

fn pdf_bytes_code(b []u8) u32 {
	mut v := u32(0)
	for c in b {
		v = (v << 8) | u32(c)
	}
	return v
}

// pdf_parse_cmap reads a ToUnicode CMap's codespace widths and its bfchar /
// bfrange entries.
fn pdf_parse_cmap(data []u8, mut f PdfFont) {
	mut l := PdfLex{
		b:   data
		pos: 0
	}
	mut toks := []PdfObj{}
	for l.pos < data.len {
		o := l.parse_obj(0) or { break }
		toks << o
	}
	mut i := 0
	for i < toks.len {
		t := toks[i]
		if t is PdfOp {
			match t.v {
				'begincodespacerange' {
					i++
					for i + 1 < toks.len {
						a := toks[i]
						if a is PdfOp {
							break
						}
						if a is PdfStr {
							if a.v.len >= 2 {
								f.two_byte = true
							} else if a.v.len == 1 {
								f.two_byte = false
							}
						}
						i += 2
					}
					continue
				}
				'beginbfchar' {
					i++
					for i + 1 < toks.len {
						a := toks[i]
						bb := toks[i + 1]
						if a is PdfOp {
							break
						}
						if a is PdfStr && bb is PdfStr {
							f.cmap[pdf_bytes_code(a.v)] = pdf_utf16be(bb.v)
							f.has_cmap = true
						}
						i += 2
					}
					continue
				}
				'beginbfrange' {
					i++
					for i + 2 < toks.len {
						a := toks[i]
						if a is PdfOp {
							break
						}
						bb := toks[i + 1]
						cc := toks[i + 2]
						if a is PdfStr && bb is PdfStr {
							lo := pdf_bytes_code(a.v)
							hi := pdf_bytes_code(bb.v)
							if hi >= lo && hi - lo <= 0xffff && hi < 0xffffffff {
								if cc is PdfStr {
									base := cc.v.clone()
									for k := lo; k <= hi; k++ {
										mut dst := base.clone()
										if dst.len >= 2 {
											off := k - lo
											mut last := (u32(dst[dst.len - 2]) << 8) | u32(dst[dst.len - 1])
											last += off
											dst[dst.len - 2] = u8(last >> 8)
											dst[dst.len - 1] = u8(last)
										}
										f.cmap[k] = pdf_utf16be(dst)
									}
									f.has_cmap = true
								} else if cc is PdfArr {
									for k := lo; k <= hi; k++ {
										idx := int(k - lo)
										if idx < cc.items.len {
											it := cc.items[idx]
											if it is PdfStr {
												f.cmap[k] = pdf_utf16be(it.v)
											}
										}
									}
									f.has_cmap = true
								}
							}
						}
						i += 3
					}
					continue
				}
				else {}
			}
		}
		i++
	}
}

fn pdf_decode_text(f PdfFont, s []u8) string {
	mut out := []u8{}
	width := if f.two_byte { 2 } else { 1 }
	mut i := 0
	for i < s.len {
		mut ccode := u32(s[i])
		mut used := 1
		if width == 2 && i + 1 < s.len {
			ccode = (u32(s[i]) << 8) | u32(s[i + 1])
			used = 2
		}
		if f.has_cmap {
			if u := f.cmap[ccode] {
				out << u.bytes()
				i += used
				continue
			}
			if width == 2 {
				// a one-byte ccode in a mixed-width codespace
				if u1 := f.cmap[u32(s[i])] {
					out << u1.bytes()
					i++
					continue
				}
			}
		}
		if width == 2 {
			// no CMap entry: an Identity ccode read as UCS-2
			if ccode >= 0x20 && !(ccode >= 0xd800 && ccode <= 0xdfff) {
				out << rune(ccode).str().bytes()
			}
		} else {
			g := f.enc[int(ccode)]
			out << g.bytes()
		}
		i += used
	}
	return out.bytestr()
}

// ── content-stream text ────────────────────────────────────────────────────

struct PdfTextOut {
mut:
	buf []u8
}

fn (mut t PdfTextOut) ends_ws() bool {
	return t.buf.len == 0 || t.buf[t.buf.len - 1] == ` ` || t.buf[t.buf.len - 1] == 10
}

fn (mut t PdfTextOut) space() {
	if !t.ends_ws() {
		t.buf << ` `
	}
}

fn (mut t PdfTextOut) newline() {
	if t.buf.len > 0 && t.buf[t.buf.len - 1] != 10 {
		for t.buf.len > 0 && t.buf[t.buf.len - 1] == ` ` {
			t.buf.delete_last()
		}
		t.buf << 10
	}
}

fn pdf_num_of(o PdfObj) f64 {
	if o is PdfNum {
		return o.v
	}
	return 0.0
}

fn pdf_page_text(doc PdfDoc, p PdfPage) !string {
	content := pdf_page_content(doc, p)!
	mut fonts := map[string]PdfFont{}
	fdict := pdf_dict(doc, p.resources.get('Font') or { PdfObj(PdfNull{}) }) or { PdfDict{} }
	mut cur := PdfFont{
		enc: pdf_base_encoding('StandardEncoding')
	}
	mut out := PdfTextOut{}
	mut l := PdfLex{
		b:   content
		pos: 0
	}
	mut operands := []PdfObj{}
	mut last_y := f64(0)
	mut have_y := false
	for {
		l.skip_ws()
		if l.pos >= content.len {
			break
		}
		o := l.parse_obj(0) or { break }
		if o !is PdfOp {
			operands << o
			continue
		}
		op := (o as PdfOp).v
		match op {
			'BI' {
				// an inline image: skip to EI after its ID data
				if idx := pdf_find(content, ' ID'.bytes(), l.pos) {
					mut j := idx + 3
					for j + 2 < content.len {
						if pdf_is_ws(content[j]) && content[j + 1] == `E` && content[j + 2] == `I`
							&& (j + 3 >= content.len || !pdf_is_regular(content[j + 3])) {
							break
						}
						j++
					}
					l.pos = j + 3
				} else {
					l.pos = content.len
				}
			}
			'Tf' {
				if operands.len >= 2 {
					nm := operands[operands.len - 2]
					if nm is PdfName {
						name := nm.v
						if name !in fonts {
							fonts[name] = pdf_load_font(doc, fdict.get(name) or { PdfObj(PdfNull{}) })
						}
						cur = fonts[name] or { cur }
					}
				}
			}
			'Tj' {
				if operands.len >= 1 {
					s := operands[operands.len - 1]
					if s is PdfStr {
						out.buf << pdf_decode_text(cur, s.v).bytes()
					}
				}
			}
			"'", '"' {
				out.newline()
				if operands.len >= 1 {
					s := operands[operands.len - 1]
					if s is PdfStr {
						out.buf << pdf_decode_text(cur, s.v).bytes()
					}
				}
			}
			'TJ' {
				if operands.len >= 1 {
					a := operands[operands.len - 1]
					if a is PdfArr {
						for it in a.items {
							if it is PdfStr {
								out.buf << pdf_decode_text(cur, it.v).bytes()
							} else if it is PdfNum {
								if it.v < -200 {
									out.space()
								}
							}
						}
					}
				}
			}
			'Td', 'TD' {
				if operands.len >= 2 {
					tx := pdf_num_of(operands[operands.len - 2])
					ty := pdf_num_of(operands[operands.len - 1])
					if ty != 0 {
						out.newline()
					} else if tx != 0 {
						out.space()
					}
				}
			}
			'Tm' {
				if operands.len >= 6 {
					y := pdf_num_of(operands[operands.len - 1])
					if have_y && y != last_y {
						out.newline()
					} else if have_y {
						out.space()
					}
					last_y = y
					have_y = true
				}
			}
			'T*' {
				out.newline()
			}
			'ET' {
				out.space()
			}
			else {}
		}
		operands.clear()
	}
	return pdf_tidy(out.buf.bytestr())
}

// pdf_tidy trims each line's trailing blanks and the page's leading and
// trailing blank lines.
fn pdf_tidy(s string) string {
	mut lines := []string{}
	for ln in s.split('\n') {
		lines << ln.trim_right(' \t')
	}
	mut a := 0
	for a < lines.len && lines[a].trim_space() == '' {
		a++
	}
	mut z := lines.len
	for z > a && lines[z - 1].trim_space() == '' {
		z--
	}
	return lines[a..z].join('\n').trim_left(' ')
}

// ── encodings and glyph names ──────────────────────────────────────────────

const pdf_winansi_hi = [`€`, `�`, `‚`, `ƒ`, `„`, `…`, `†`, `‡`, `ˆ`, `‰`, `Š`, `‹`, `Œ`,
	`�`, `Ž`, `�`, `�`, `‘`, `’`, `“`, `”`, `•`, `–`, `—`, `˜`, `™`, `š`, `›`, `œ`,
	`�`, `ž`, `Ÿ`]

const pdf_macroman_hi = 'ÄÅÇÉÑÖÜáàâäãåçéèêëíìîïñóòôöõúùûü†°¢£§•¶ß®©™´¨≠ÆØ∞±≤≥¥µ∂∑∏π∫ªºΩæø¿¡¬√ƒ≈∆«»… ÀÃÕŒœ–—“”‘’÷◊ÿŸ⁄€‹›ﬁﬂ‡·‚„‰ÂÊÁËÈÍÎÏÌÓÔÒÚÛÙıˆ˜¯˘˙˚¸˝˛ˇ'

const pdf_latin1_names = ['space', 'exclamdown', 'cent', 'sterling', 'currency', 'yen', 'brokenbar',
	'section', 'dieresis', 'copyright', 'ordfeminine', 'guillemotleft', 'logicalnot', 'hyphen',
	'registered', 'macron', 'degree', 'plusminus', 'twosuperior', 'threesuperior', 'acute', 'mu',
	'paragraph', 'periodcentered', 'cedilla', 'onesuperior', 'ordmasculine', 'guillemotright',
	'onequarter', 'onehalf', 'threequarters', 'questiondown', 'Agrave', 'Aacute', 'Acircumflex',
	'Atilde', 'Adieresis', 'Aring', 'AE', 'Ccedilla', 'Egrave', 'Eacute', 'Ecircumflex', 'Edieresis',
	'Igrave', 'Iacute', 'Icircumflex', 'Idieresis', 'Eth', 'Ntilde', 'Ograve', 'Oacute',
	'Ocircumflex', 'Otilde', 'Odieresis', 'multiply', 'Oslash', 'Ugrave', 'Uacute', 'Ucircumflex',
	'Udieresis', 'Yacute', 'Thorn', 'germandbls', 'agrave', 'aacute', 'acircumflex', 'atilde',
	'adieresis', 'aring', 'ae', 'ccedilla', 'egrave', 'eacute', 'ecircumflex', 'edieresis', 'igrave',
	'iacute', 'icircumflex', 'idieresis', 'eth', 'ntilde', 'ograve', 'oacute', 'ocircumflex',
	'otilde', 'odieresis', 'divide', 'oslash', 'ugrave', 'uacute', 'ucircumflex', 'udieresis',
	'yacute', 'thorn', 'ydieresis']

const pdf_ascii_names = ['space', 'exclam', 'quotedbl', 'numbersign', 'dollar', 'percent',
	'ampersand', 'quotesingle', 'parenleft', 'parenright', 'asterisk', 'plus', 'comma', 'hyphen',
	'period', 'slash', 'zero', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine',
	'colon', 'semicolon', 'less', 'equal', 'greater', 'question', 'at']

const pdf_ascii_names2 = ['bracketleft', 'backslash', 'bracketright', 'asciicircum', 'underscore',
	'grave']

const pdf_ascii_names3 = ['braceleft', 'bar', 'braceright', 'asciitilde']

__global g_pdf_extra_glyphs voidptr

// pdf_extra_glyphs is built on first use and published once (cx-core-code#63): a const map is
// built before main by every program, a built executable's start-up included (cx-private#2068).
fn pdf_extra_glyphs() map[string]string {
	p := C.atomic_load_ptr(unsafe { voidptr(&g_pdf_extra_glyphs) })
	if p != unsafe { nil } {
		return unsafe { *(&map[string]string(voidptr(p))) }
	}
	m := &map[string]string{}
	unsafe {
		*m = pdf_extra_glyphs_build()
	}
	C.atomic_store_ptr(unsafe { voidptr(&g_pdf_extra_glyphs) }, voidptr(m))
	return *m
}

fn pdf_extra_glyphs_build() map[string]string {
	return {
		'quoteleft':      '‘'
		'quoteright':     '’'
		'quotedblleft':   '“'
		'quotedblright':  '”'
		'quotesinglbase': '‚'
		'quotedblbase':   '„'
		'endash':         '–'
		'emdash':         '—'
		'bullet':         '•'
		'ellipsis':       '…'
		'dagger':         '†'
		'daggerdbl':      '‡'
		'trademark':      '™'
		'perthousand':    '‰'
		'fi':             'fi'
		'fl':             'fl'
		'ff':             'ff'
		'ffi':            'ffi'
		'ffl':            'ffl'
		'Euro':           '€'
		'florin':         'ƒ'
		'circumflex':     'ˆ'
		'tilde':          '˜'
		'Scaron':         'Š'
		'scaron':         'š'
		'Zcaron':         'Ž'
		'zcaron':         'ž'
		'OE':             'Œ'
		'oe':             'œ'
		'Ydieresis':      'Ÿ'
		'guilsinglleft':  '‹'
		'guilsinglright': '›'
		'dotlessi':       'ı'
		'minus':          '−'
		'nbspace':        ' '
		'sfthyphen':      '­'
		'fraction':       '⁄'
		'Lslash':         'Ł'
		'lslash':         'ł'
	}
}

fn pdf_glyph_unicode(name string) string {
	if name.len == 1 && ((name[0] >= `a` && name[0] <= `z`) || (name[0] >= `A` && name[0] <= `Z`)) {
		return name
	}
	if g := pdf_extra_glyphs()[name] {
		return g
	}
	for k, n in pdf_ascii_names {
		if n == name {
			return [u8(0x20 + k)].bytestr()
		}
	}
	for k, n in pdf_ascii_names2 {
		if n == name {
			return [u8(0x5b + k)].bytestr()
		}
	}
	for k, n in pdf_ascii_names3 {
		if n == name {
			return [u8(0x7b + k)].bytestr()
		}
	}
	for k, n in pdf_latin1_names {
		if n == name {
			return rune(0xa0 + k).str()
		}
	}
	if name.starts_with('uni') && name.len >= 7 {
		mut out := []rune{}
		mut i := 3
		for i + 4 <= name.len {
			v := strconv.parse_uint(name[i..i + 4], 16, 32) or { break }
			out << rune(v)
			i += 4
		}
		if out.len > 0 {
			return out.string()
		}
	}
	if name.starts_with('u') && name.len >= 5 && name.len <= 7 {
		if v := strconv.parse_uint(name[1..], 16, 32) {
			return rune(v).str()
		}
	}
	base := name.all_before('.')
	if base != name && base.len > 0 {
		return pdf_glyph_unicode(base)
	}
	return ''
}

// pdf_base_encoding answers the 256-entry ccode → text table of a named base
// encoding (WinAnsi, MacRoman, Standard; Latin-1 for a symbolic font's
// built-in, read ccode for ccode).
fn pdf_base_encoding(name string) []string {
	mut t := []string{len: 256, init: ''}
	for c in 0x20 .. 0x7f {
		t[c] = [u8(c)].bytestr()
	}
	match name {
		'WinAnsiEncoding' {
			for k, r in pdf_winansi_hi {
				if r != `�` {
					t[0x80 + k] = r.str()
				}
			}
			for c in 0xa0 .. 0x100 {
				t[c] = rune(c).str()
			}
		}
		'MacRomanEncoding' {
			rs := pdf_macroman_hi.runes()
			for k, r in rs {
				if 0x80 + k < 256 {
					t[0x80 + k] = r.str()
				}
			}
		}
		'Latin1', 'PDFDocEncoding' {
			for c in 0xa0 .. 0x100 {
				t[c] = rune(c).str()
			}
		}
		else {
			// StandardEncoding (Type 1 fonts' built-in default)
			t[0x27] = '’'
			t[0x60] = '‘'
			std := {
				0xa1: 'exclamdown'
				0xa2: 'cent'
				0xa3: 'sterling'
				0xa5: 'yen'
				0xa7: 'section'
				0xa9: 'quotesingle'
				0xaa: 'quotedblleft'
				0xab: 'guillemotleft'
				0xac: 'guilsinglleft'
				0xad: 'guilsinglright'
				0xae: 'fi'
				0xaf: 'fl'
				0xb1: 'endash'
				0xb2: 'dagger'
				0xb3: 'daggerdbl'
				0xb4: 'periodcentered'
				0xb6: 'paragraph'
				0xb7: 'bullet'
				0xb8: 'quotesinglbase'
				0xb9: 'quotedblbase'
				0xba: 'quotedblright'
				0xbb: 'guillemotright'
				0xbc: 'ellipsis'
				0xbd: 'perthousand'
				0xbf: 'questiondown'
				0xc1: 'grave'
				0xc2: 'acute'
				0xc3: 'circumflex'
				0xc4: 'tilde'
				0xc8: 'dieresis'
				0xd0: 'emdash'
				0xe1: 'AE'
				0xe8: 'Lslash'
				0xe9: 'Oslash'
				0xea: 'OE'
				0xf1: 'ae'
				0xf5: 'dotlessi'
				0xf8: 'lslash'
				0xf9: 'oslash'
				0xfa: 'oe'
				0xfb: 'germandbls'
			}
			for c, g in std {
				t[c] = pdf_glyph_unicode(g)
			}
		}
	}
	return t
}

// ── the verbs ──────────────────────────────────────────────────────────────

fn pdf_map(keys []string, vals []cx.Node) cx.Node {
	mut entries := []cx.MapEntry{cap: keys.len}
	for i, k in keys {
		entries << cx.mk_entry(k, vals[i])
	}
	return cx.mk_map(entries)
}

fn pdf_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

fn pdf_err_node(e IError) cx.Node {
	msg := e.msg()
	if idx := msg.index('|') {
		return mk_err(msg[..idx], msg[idx + 1..])
	}
	return mk_err(pdf_err_malformed, 'pdf: ${msg}')
}

fn pdf_open(b []u8) !(PdfDoc, []PdfPage) {
	doc := pdf_scan(b)!
	pages := pdf_pages(doc)!
	return doc, pages
}

fn pdf_page_texts(b []u8) ![]string {
	doc, pages := pdf_open(b)!
	mut out := []string{cap: pages.len}
	for p in pages {
		out << pdf_page_text(doc, p)!
	}
	return out
}

fn pdf_info(b []u8) !cx.Node {
	doc := pdf_scan(b)!
	mut keys := []string{}
	mut vals := []cx.Node{}
	for k := doc.trailers.len - 1; k >= 0; k-- {
		inf := doc.trailers[k].get('Info') or { continue }
		d := pdf_dict(doc, inf) or { continue }
		for i, key in d.keys {
			v := pdf_resolve(doc, d.vals[i])
			if v is PdfStr {
				keys << key
				vals << bytes_string_node(pdf_text_string(v.v))
			} else if v is PdfName {
				keys << key
				vals << bytes_string_node(v.v)
			}
		}
		break
	}
	return pdf_map(keys, vals)
}

// pdf_text_string decodes a PDF text string: UTF-16BE behind its byte-order
// mark, UTF-8 behind its mark (PDF 2.0), else PDFDocEncoding (Latin-1 for
// the printable range).
fn pdf_text_string(b []u8) string {
	if b.len >= 2 && b[0] == 0xfe && b[1] == 0xff {
		return pdf_utf16be(b[2..])
	}
	if b.len >= 3 && b[0] == 0xef && b[1] == 0xbb && b[2] == 0xbf {
		return b[3..].bytestr()
	}
	enc := pdf_base_encoding('PDFDocEncoding')
	mut out := []u8{}
	for c in b {
		if c < 0x20 {
			if c == 9 || c == 10 || c == 13 {
				out << c
			}
			continue
		}
		out << enc[int(c)].bytes()
	}
	return out.bytestr()
}

fn pdf_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'pdf-text' {
			if args.len != 1 {
				return none
			}
			b := arg_bytes(args[0]) or { return none }
			texts := pdf_page_texts(b) or { return pdf_err_node(err) }
			return bytes_string_node(texts.join('\n'))
		}
		'pdf-pages' {
			if args.len != 1 {
				return none
			}
			b := arg_bytes(args[0]) or { return none }
			texts := pdf_page_texts(b) or { return pdf_err_node(err) }
			return pdf_seq(texts.map(bytes_string_node(it)))
		}
		'pdf-page-count' {
			if args.len != 1 {
				return none
			}
			b := arg_bytes(args[0]) or { return none }
			_, pages := pdf_open(b) or { return pdf_err_node(err) }
			return bytes_int_node(pages.len)
		}
		'pdf-info' {
			if args.len != 1 {
				return none
			}
			b := arg_bytes(args[0]) or { return none }
			return pdf_info(b) or { pdf_err_node(err) }
		}
		else {
			return none
		}
	}
}
