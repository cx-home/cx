module code

import cx
import math
import strings

// stdlib_pdf_write.v — PDF GENERATION for cx-stdlib/pdf (pdf.md §7;
// cx-private#748: the capability scope + the determinism constraint). Two
// separable stages, both PURE, so the back end is never load-bearing:
//
//   layout  DOCUMENT → LAYOUT   flows a document ([doc [h1 …] [p …] [hr]
//                               [page-break]]) onto pages: word wrapping by
//                               the standard fonts' own metrics, pagination,
//                               resolved positions. The answer is an ordinary
//                               CX value — a [pdf-layout [page [text …]…]…]
//                               document — content-addressable, diffable,
//                               fixture-testable with no renderer present.
//   write   LAYOUT → PDF BYTES  mechanical: pages, text runs, rules and boxes
//                               as a PDF 1.4 file.
//
// DETERMINISM is the design constraint (#748): the same input yields the
// same bytes, so a rendered document is a stable value — cacheable,
// content-addressed, comparable. The writer stamps no CreationDate or
// ModDate, no random /ID, uses no font subset tags, writes objects in one
// fixed order with fixed number formatting, and leaves streams uncompressed.
//
// FONTS are the twelve Latin standard Type 1 fonts every PDF reader carries
// (Helvetica, Times, Courier — regular, bold, italic/oblique, bold italic),
// referenced by name under WinAnsiEncoding, never embedded — which is what
// keeps the output small and byte-stable. Their text is printable ASCII
// (U+0020–U+007E); any other character refuses CXER7204 by name rather than
// rendering a wrong glyph: embedding, subsetting and shaping for other
// scripts are a whole-phase commitment (#748) and are not claimed here.

const pdf_err_layout = 'cx-err:CXER7203' // E_PDF_LAYOUT_INVALID
const pdf_err_unencodable = 'cx-err:CXER7204' // E_PDF_UNENCODABLE

// the widths (1/1000 em) of U+0020..U+007E in each base family's AFM
const pdf_w_helvetica = [278, 278, 355, 556, 556, 889, 667, 191, 333, 333, 389, 584, 278, 333,
	278, 278, 556, 556, 556, 556, 556, 556, 556, 556, 556, 556, 278, 278, 584, 584, 584, 556, 1015,
	667, 667, 722, 722, 667, 611, 778, 722, 278, 500, 667, 556, 833, 722, 778, 667, 778, 722, 667,
	611, 722, 667, 944, 667, 667, 611, 278, 278, 278, 469, 556, 333, 556, 556, 500, 556, 556, 278,
	556, 556, 222, 222, 500, 222, 833, 556, 556, 556, 556, 333, 500, 278, 556, 500, 722, 500, 500,
	500, 334, 260, 334, 584]
const pdf_w_helvetica_bold = [278, 333, 474, 556, 556, 889, 722, 238, 333, 333, 389, 584, 278,
	333, 278, 278, 556, 556, 556, 556, 556, 556, 556, 556, 556, 556, 333, 333, 584, 584, 584, 611,
	975, 722, 722, 722, 722, 667, 611, 778, 722, 278, 556, 722, 611, 833, 722, 778, 667, 778, 722,
	667, 611, 722, 667, 944, 667, 667, 611, 333, 278, 333, 584, 556, 333, 556, 611, 556, 611, 556,
	333, 611, 611, 278, 278, 556, 278, 889, 611, 611, 611, 611, 389, 556, 333, 611, 556, 778, 556,
	556, 500, 389, 280, 389, 584]
const pdf_w_times = [250, 333, 408, 500, 500, 833, 778, 180, 333, 333, 500, 564, 250, 333, 250,
	278, 500, 500, 500, 500, 500, 500, 500, 500, 500, 500, 278, 278, 564, 564, 564, 444, 921, 722,
	667, 667, 722, 611, 556, 722, 722, 333, 389, 722, 611, 889, 722, 722, 556, 722, 667, 556, 611,
	722, 722, 944, 722, 722, 611, 333, 278, 333, 469, 500, 333, 444, 500, 444, 500, 444, 333, 500,
	500, 278, 278, 500, 278, 778, 500, 500, 500, 500, 333, 389, 278, 500, 500, 722, 500, 500, 444,
	480, 200, 480, 541]
const pdf_w_times_bold = [250, 333, 555, 500, 500, 1000, 833, 278, 333, 333, 500, 570, 250, 333,
	250, 278, 500, 500, 500, 500, 500, 500, 500, 500, 500, 500, 333, 333, 570, 570, 570, 500, 930,
	722, 667, 722, 722, 667, 611, 778, 778, 389, 500, 778, 667, 944, 722, 778, 611, 778, 722, 556,
	667, 722, 722, 1000, 722, 722, 667, 333, 278, 333, 581, 500, 333, 500, 556, 444, 556, 444, 333,
	500, 556, 278, 333, 556, 278, 833, 556, 500, 556, 556, 444, 389, 333, 556, 500, 722, 500, 500,
	444, 394, 220, 394, 520]
const pdf_w_times_italic = [250, 333, 420, 500, 500, 833, 778, 214, 333, 333, 500, 675, 250, 333,
	250, 278, 500, 500, 500, 500, 500, 500, 500, 500, 500, 500, 333, 333, 675, 675, 675, 500, 920,
	611, 611, 667, 722, 611, 611, 722, 722, 333, 444, 667, 556, 833, 667, 722, 611, 722, 611, 500,
	556, 722, 611, 833, 611, 556, 556, 389, 278, 389, 422, 500, 333, 500, 500, 444, 500, 444, 278,
	500, 500, 278, 278, 444, 278, 722, 500, 500, 500, 500, 389, 389, 278, 500, 444, 667, 444, 444,
	389, 400, 275, 400, 541]
const pdf_w_times_bolditalic = [250, 389, 555, 500, 500, 833, 778, 278, 333, 333, 500, 570, 250,
	333, 250, 278, 500, 500, 500, 500, 500, 500, 500, 500, 500, 500, 333, 333, 570, 570, 570, 500,
	832, 667, 667, 667, 722, 667, 667, 722, 778, 389, 500, 667, 611, 889, 722, 722, 611, 722, 667,
	556, 611, 722, 667, 889, 667, 611, 611, 333, 278, 333, 570, 500, 333, 500, 500, 444, 500, 444,
	333, 500, 556, 278, 278, 500, 278, 778, 556, 500, 500, 500, 389, 389, 278, 556, 444, 667, 500,
	444, 389, 348, 220, 348, 570]

struct PdfStdFont {
	key  string // the layout's spelling
	base string // the PDF BaseFont
}

const pdf_fonts = [
	PdfStdFont{'helvetica', 'Helvetica'},
	PdfStdFont{'helvetica-bold', 'Helvetica-Bold'},
	PdfStdFont{'helvetica-oblique', 'Helvetica-Oblique'},
	PdfStdFont{'helvetica-boldoblique', 'Helvetica-BoldOblique'},
	PdfStdFont{'times-roman', 'Times-Roman'},
	PdfStdFont{'times-bold', 'Times-Bold'},
	PdfStdFont{'times-italic', 'Times-Italic'},
	PdfStdFont{'times-bolditalic', 'Times-BoldItalic'},
	PdfStdFont{'courier', 'Courier'},
	PdfStdFont{'courier-bold', 'Courier-Bold'},
	PdfStdFont{'courier-oblique', 'Courier-Oblique'},
	PdfStdFont{'courier-boldoblique', 'Courier-BoldOblique'},
]

fn pdf_font_names() string {
	return pdf_fonts.map(it.key).join(', ')
}

fn pdf_font_base(key string) ?string {
	for f in pdf_fonts {
		if f.key == key {
			return f.base
		}
	}
	return none
}

// pdf_char_width answers one ASCII character's width in 1/1000 em.
fn pdf_char_width(font string, c u8) int {
	i := int(c) - 32
	if font.starts_with('courier') {
		return 600
	}
	if font.starts_with('helvetica') {
		// the oblique faces share the upright metrics
		return if font.contains('bold') { pdf_w_helvetica_bold[i] } else { pdf_w_helvetica[i] }
	}
	return match font {
		'times-bold' { pdf_w_times_bold[i] }
		'times-italic' { pdf_w_times_italic[i] }
		'times-bolditalic' { pdf_w_times_bolditalic[i] }
		else { pdf_w_times[i] }
	}
}

// pdf_check_text refuses a character the standard fonts cannot show.
fn pdf_check_text(s string) ! {
	for i, c in s {
		if c < 0x20 || c > 0x7e {
			r := s[i..].runes()
			ch := if r.len > 0 { r[0].str() } else { '?' }
			return error('${pdf_err_unencodable}|E_PDF_UNENCODABLE: `${ch}` (U+${u32(if r.len > 0 { r[0] } else { 0 }).hex().to_upper()}) is outside the standard fonts\' printable ASCII — embedding fonts for other characters is not claimed (pdf.md §7)')
		}
	}
}

// pdf_text_width answers a run's width in points.
pub fn pdf_text_width(s string, font string, size f64) f64 {
	mut w := 0
	for c in s {
		if c >= 0x20 && c <= 0x7e {
			w += pdf_char_width(font, c)
		}
	}
	return f64(w) * size / 1000.0
}

// pdf_num writes a number deterministically: at most two decimals, trailing
// zeros and a trailing point dropped, never an exponent.
fn pdf_num(v f64) string {
	r := math.round(v * 100.0) / 100.0
	mut s := '${r:.2f}'
	if s.contains('.') {
		s = s.trim_right('0').trim_right('.')
	}
	if s == '-0' {
		s = '0'
	}
	return s
}

fn pdf_escape(s string) string {
	mut b := strings.new_builder(s.len + 8)
	for c in s {
		if c == `(` || c == `)` || c == `\\` {
			b.write_u8(`\\`)
		}
		b.write_u8(c)
	}
	return b.str()
}

fn pdf_el_text(e cx.Element) string {
	mut parts := []string{}
	for it in e.items {
		if it.is_text_node() {
			parts << it.text_node().value
		} else if it.is_scalar_node() {
			parts << pdf_scalar_str(it)
		}
	}
	return parts.join(' ')
}

// pdf_stray_item answers whether an item beside the elements of a container
// that holds only elements is content the layout would drop — anything but a
// whitespace-only text run (cx-core-code#84: pdf.md §7.1/§7.5 refuse
// CXER7203, never flatten or drop).
fn pdf_stray_item(it cx.Node) bool {
	if it.is_element() {
		return false
	}
	if it.is_text_node() {
		return it.text_node().value.trim_space() != ''
	}
	return true
}

// pdf_has_content answers whether an element holds anything a layout would
// read (an element, or text that is not only whitespace).
fn pdf_has_content(e cx.Element) bool {
	for ch in e.items {
		if ch.is_element() || pdf_stray_item(ch) {
			return true
		}
	}
	return false
}

// pdf_stray_desc names a dropped item for the refusal.
fn pdf_stray_desc(it cx.Node) string {
	if it.is_text_node() {
		return 'the text `${it.text_node().value.trim_space()}`'
	}
	if it.is_scalar_node() {
		return 'the value `${pdf_scalar_str(it)}`'
	}
	return 'a non-element item'
}

fn pdf_attr_num(e cx.Element, name string, dflt f64) !f64 {
	for a in e.attrs {
		if a.name == name {
			s := cx.scalar_value_str_public(a.value)
			v := s.f64()
			if s == '' || (v == 0 && s.trim_left('-+0.') != '') {
				return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: [${e.name} ${name}=…] is not a number: `${s}`')
			}
			return v
		}
	}
	return dflt
}

fn pdf_attr_str(e cx.Element, name string, dflt string) string {
	for a in e.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return dflt
}

// ── stage 2: LAYOUT → PDF bytes ──────────────────────────────────────────────

struct PdfOutW {
mut:
	buf     []u8
	offsets []int // object n's byte offset at index n-1
}

fn (mut o PdfOutW) obj(n int, body string) {
	for o.offsets.len < n {
		o.offsets << 0
	}
	o.offsets[n - 1] = o.buf.len
	o.buf << '${n} 0 obj\n${body}\nendobj\n'.bytes()
}

// pdf_write renders a [pdf-layout …] value as the bytes of a PDF 1.4 file.
pub fn pdf_write(layout cx.Node) ![]u8 {
	if !layout.is_element() || layout.element_head().name != 'pdf-layout' {
		return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: pdf:write takes a [pdf-layout [page …]…] value (pdf.md §7.2)')
	}
	le := layout.element()
	mut pages := []cx.Element{}
	mut info := ?cx.Element(none)
	for it in le.items {
		if !it.is_element() {
			if pdf_stray_item(it) {
				return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: [pdf-layout] holds [page …] and [info …] — ${pdf_stray_desc(it)} beside them is not laid out (pdf.md §7.2)')
			}
			continue
		}
		e := it.element()
		match e.name {
			'page' { pages << e }
			'info' { info = *e }
			else { return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: [pdf-layout] holds [page …] and [info …], not [${e.name} …]') }
		}
	}
	if pages.len == 0 {
		return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: a [pdf-layout] has at least one [page …]')
	}
	// the fonts in first-use order: F1, F2, … (a fixed order is a fixed file)
	mut fonts := []string{}
	mut contents := []string{}
	mut boxes := []string{}
	for p in pages {
		w := pdf_attr_num(p, 'width', 595)!
		h := pdf_attr_num(p, 'height', 842)!
		if w <= 0 || h <= 0 {
			return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: a page has a positive width and height')
		}
		boxes << '[0 0 ${pdf_num(w)} ${pdf_num(h)}]'
		mut cs := strings.new_builder(256)
		for it in p.items {
			if !it.is_element() {
				if pdf_stray_item(it) {
					return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: a [page] holds [text …], [line …] and [rect …] — ${pdf_stray_desc(it)} in it is not drawn (pdf.md §7.2)')
				}
				continue
			}
			e := it.element()
			match e.name {
				'text' {
					for ch in e.items {
						if ch.is_element() {
							return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: [text] holds a string — [${ch.element_head().name} …] inside it is not drawn (pdf.md §7.2)')
						}
					}
					font := pdf_attr_str(e, 'font', 'helvetica')
					if _ := pdf_font_base(font) {
					} else {
						return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: the font `${font}` is not one of the standard fonts (${pdf_font_names()})')
					}
					size := pdf_attr_num(e, 'size', 12)!
					x := pdf_attr_num(e, 'x', 0)!
					y := pdf_attr_num(e, 'y', 0)!
					s := pdf_el_text(e)
					pdf_check_text(s)!
					mut fi := fonts.index(font)
					if fi < 0 {
						fonts << font
						fi = fonts.len - 1
					}
					cs.write_string('BT /F${fi + 1} ${pdf_num(size)} Tf ${pdf_num(x)} ${pdf_num(y)} Td (${pdf_escape(s)}) Tj ET\n')
				}
				'line' {
					lw := pdf_attr_num(e, 'width', 1)!
					cs.write_string('${pdf_num(lw)} w ${pdf_num(pdf_attr_num(e, 'x1', 0)!)} ${pdf_num(pdf_attr_num(e,
						'y1', 0)!)} m ${pdf_num(pdf_attr_num(e, 'x2', 0)!)} ${pdf_num(pdf_attr_num(e,
						'y2', 0)!)} l S\n')
				}
				'rect' {
					x := pdf_attr_num(e, 'x', 0)!
					y := pdf_attr_num(e, 'y', 0)!
					rw := pdf_attr_num(e, 'w', 0)!
					rh := pdf_attr_num(e, 'h', 0)!
					fill := pdf_attr_str(e, 'fill', 'false') == 'true'
					stroke := pdf_attr_str(e, 'stroke', 'true') == 'true'
					gray := pdf_attr_num(e, 'gray', 0)!
					if gray < 0 || gray > 1 {
						return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: [rect gray=…] is between 0 and 1')
					}
					op := if fill && stroke {
						'B'
					} else if fill {
						'f'
					} else {
						'S'
					}
					cs.write_string('q ${pdf_num(gray)} g ${pdf_num(x)} ${pdf_num(y)} ${pdf_num(rw)} ${pdf_num(rh)} re ${op} Q\n')
				}
				else {
					return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: a [page] holds [text …], [line …] and [rect …], not [${e.name} …]')
				}
			}
		}
		contents << cs.str()
	}
	// object numbering: 1 catalog, 2 pages, 3..(2+F) fonts, then per page
	// (page, contents), then info
	nf := fonts.len
	first_page := 3 + nf
	mut o := PdfOutW{}
	o.buf << '%PDF-1.4\n%\xe2\xe3\xcf\xd3\n'.bytes()
	o.obj(1, '<< /Type /Catalog /Pages 2 0 R >>')
	mut kids := []string{}
	for i in 0 .. pages.len {
		kids << '${first_page + 2 * i} 0 R'
	}
	o.obj(2, '<< /Type /Pages /Kids [${kids.join(' ')}] /Count ${pages.len} >>')
	for i, f in fonts {
		base := pdf_font_base(f) or { '' }
		o.obj(3 + i, '<< /Type /Font /Subtype /Type1 /BaseFont /${base} /Encoding /WinAnsiEncoding >>')
	}
	mut fres := []string{}
	for i in 0 .. nf {
		fres << '/F${i + 1} ${3 + i} 0 R'
	}
	for i, c in contents {
		pn := first_page + 2 * i
		o.obj(pn, '<< /Type /Page /Parent 2 0 R /MediaBox ${boxes[i]} /Resources << /Font << ${fres.join(' ')} >> >> /Contents ${pn + 1} 0 R >>')
		o.obj(pn + 1, '<< /Length ${c.len} >>\nstream\n${c}endstream')
	}
	mut info_ref := ''
	if inf := info {
		n := first_page + 2 * pages.len
		mut d := []string{}
		for key in ['title', 'author', 'subject', 'keywords'] {
			v := pdf_attr_str(inf, key, '')
			if v != '' {
				pdf_check_text(v)!
				d << '/${key.capitalize()} (${pdf_escape(v)})'
			}
		}
		d << '/Producer (cx-stdlib/pdf)'
		o.obj(n, '<< ${d.join(' ')} >>')
		info_ref = ' /Info ${n} 0 R'
	}
	xref := o.buf.len
	mut x := strings.new_builder(64 + 20 * o.offsets.len)
	x.write_string('xref\n0 ${o.offsets.len + 1}\n0000000000 65535 f \n')
	for off in o.offsets {
		x.write_string('${off:010d} 00000 n \n')
	}
	x.write_string('trailer\n<< /Size ${o.offsets.len + 1} /Root 1 0 R${info_ref} >>\nstartxref\n${xref}\n%%EOF\n')
	o.buf << x.str().bytes()
	return o.buf
}

// ── stage 1: DOCUMENT → LAYOUT ───────────────────────────────────────────────

struct PdfFlowW {
mut:
	pages  []cx.Node
	items  []cx.Node
	y      f64
	width  f64
	height f64
	margin f64
}

fn (mut f PdfFlowW) new_page() {
	if f.items.len > 0 || f.pages.len == 0 {
		f.pages << cx.mk_element(cx.Element{
			name:  'page'
			attrs: [pdf_attr('width', f.width), pdf_attr('height', f.height)]
			items: f.items
		})
	}
	f.items = []cx.Node{}
	f.y = f.height - f.margin
}

fn pdf_attr(name string, v f64) cx.Attribute {
	s := pdf_num(v)
	if s.contains('.') {
		// an exact decimal coordinate, typed (never a string that looks like one)
		return cx.Attribute{
			name:      name
			value:     cx.sv_string(s)
			has_dtype: true
			dtype:     .decimal_type
		}
	}
	return cx.Attribute{
		name:  name
		value: cx.sv_of(s.i64())
	}
}

fn (mut f PdfFlowW) need(h f64) {
	if f.y - h < f.margin && f.items.len > 0 {
		f.pages << cx.mk_element(cx.Element{
			name:  'page'
			attrs: [pdf_attr('width', f.width), pdf_attr('height', f.height)]
			items: f.items
		})
		f.items = []cx.Node{}
		f.y = f.height - f.margin
	}
}

fn pdf_text_el(x f64, y f64, font string, size f64, s string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'text'
		attrs: [pdf_attr('x', x), pdf_attr('y', y), cx.Attribute{
			name:  'font'
			value: cx.sv_string(font)
		}, pdf_attr('size', size)]
		items: [cx.mk_string(s)]
	})
}

// pdf_wrap breaks a paragraph into lines no wider than `width` points by the
// font's metrics, greedily at spaces; a single word wider than the line is
// kept whole on its own line (never split mid-word, never dropped).
pub fn pdf_wrap(text string, font string, size f64, width f64) []string {
	words := text.fields()
	mut lines := []string{}
	mut cur := ''
	for w in words {
		cand := if cur == '' { w } else { cur + ' ' + w }
		if cur != '' && pdf_text_width(cand, font, size) > width {
			lines << cur
			cur = w
		} else {
			cur = cand
		}
	}
	if cur != '' {
		lines << cur
	}
	return lines
}

// pdf_layout flows a [doc …] onto pages (pdf.md §7.1).
pub fn pdf_layout(doc cx.Node) !cx.Node {
	if !doc.is_element() || doc.element_head().name != 'doc' {
		return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: pdf:layout takes a [doc …] value (pdf.md §7.1)')
	}
	d := doc.element()
	size_name := pdf_attr_str(d, 'page-size', 'a4')
	mut w := 595.0
	mut h := 842.0
	if size_name == 'letter' {
		w = 612.0
		h = 792.0
	} else if size_name != 'a4' {
		return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: page-size is a4 or letter, not `${size_name}`')
	}
	margin := pdf_attr_num(d, 'margin', 72)!
	base_font := pdf_attr_str(d, 'font', 'helvetica')
	if _ := pdf_font_base(base_font) {
	} else {
		return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: the font `${base_font}` is not one of the standard fonts (${pdf_font_names()})')
	}
	base_size := pdf_attr_num(d, 'size', 11)!
	if margin < 0 || margin * 2 >= w || base_size <= 0 {
		return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: the margin leaves no line, or the size is not positive')
	}
	bold := if base_font.starts_with('times') {
		'times-bold'
	} else if base_font.starts_with('courier') {
		'courier-bold'
	} else {
		'helvetica-bold'
	}
	mut f := PdfFlowW{
		width:  w
		height: h
		margin: margin
		y:      h - margin
	}
	line_w := w - 2 * margin
	mut title := ''
	for it in d.items {
		if !it.is_element() {
			if pdf_stray_item(it) {
				return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: a [doc] holds blocks ([h1] [h2] [h3] [p] [hr] [page-break]) — ${pdf_stray_desc(it)} between them is not laid out (pdf.md §7.1)')
			}
			continue
		}
		e := it.element()
		if (e.name == 'hr' || e.name == 'page-break') && pdf_has_content(e) {
			return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: [${e.name}] holds nothing — its content is not laid out (pdf.md §7.1)')
		}
		match e.name {
			'h1', 'h2', 'h3', 'p' {
				for ch in e.items {
					if ch.is_element() {
						return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: [${e.name}] holds text — inline markup ([${ch.element_head().name} …]) is not laid out (pdf.md §7.1)')
					}
				}
				text := pdf_el_text(e)
				pdf_check_text(text)!
				mut font := base_font
				mut size := base_size
				if e.name == 'h1' {
					font = bold
					size = base_size * 2
				} else if e.name == 'h2' {
					font = bold
					size = base_size * 1.5
				} else if e.name == 'h3' {
					font = bold
					size = base_size * 1.2
				}
				if e.name == 'h1' && title == '' {
					title = text
				}
				lh := size * 1.2
				for ln in pdf_wrap(text, font, size, line_w) {
					f.need(lh)
					f.y -= lh
					f.items << pdf_text_el(margin, f.y + size * 0.2, font, size, ln)
				}
				f.y -= size * 0.5
			}
			'hr' {
				f.need(base_size)
				f.y -= base_size * 0.5
				f.items << cx.mk_element(cx.Element{
					name:  'line'
					attrs: [pdf_attr('x1', margin), pdf_attr('y1', f.y), pdf_attr('x2', w - margin),
						pdf_attr('y2', f.y), pdf_attr('width', 0.5)]
				})
				f.y -= base_size * 0.5
			}
			'page-break' {
				f.new_page()
			}
			else {
				return error('${pdf_err_layout}|E_PDF_LAYOUT_INVALID: a [doc] holds [h1] [h2] [h3] [p] [hr] [page-break], not [${e.name} …] (pdf.md §7.1)')
			}
		}
	}
	if f.items.len > 0 || f.pages.len == 0 {
		f.pages << cx.mk_element(cx.Element{
			name:  'page'
			attrs: [pdf_attr('width', f.width), pdf_attr('height', f.height)]
			items: f.items
		})
	}
	mut out := []cx.Node{}
	doc_title := pdf_attr_str(d, 'title', title)
	if doc_title != '' {
		mut iattrs := [cx.Attribute{
			name:  'title'
			value: cx.sv_string(doc_title)
		}]
		author := pdf_attr_str(d, 'author', '')
		if author != '' {
			iattrs << cx.Attribute{
				name:  'author'
				value: cx.sv_string(author)
			}
		}
		out << cx.mk_element(cx.Element{
			name:  'info'
			attrs: iattrs
		})
	}
	out << f.pages
	return cx.mk_element(cx.Element{
		name:  'pdf-layout'
		items: out
	})
}

fn pdf_write_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'pdf-write' {
			if args.len != 1 {
				return none
			}
			b := pdf_write(args[0]) or { return pdf_err_node(err) }
			return bytes_node(b)
		}
		'pdf-layout' {
			if args.len != 1 {
				return none
			}
			return pdf_layout(args[0]) or { pdf_err_node(err) }
		}
		'pdf-text-width' {
			if args.len != 3 {
				return none
			}
			s := pdf_scalar_text(args[0]) or { return none }
			font := pdf_scalar_text(args[1]) or { return none }
			if _ := pdf_font_base(font) {
			} else {
				return mk_err(pdf_err_layout, 'E_PDF_LAYOUT_INVALID: the font `${font}` is not one of the standard fonts (${pdf_font_names()})')
			}
			size := (pdf_scalar_text(args[2]) or { return none }).f64()
			pdf_check_text(s) or { return pdf_err_node(err) }
			return cx.mk_scalar_node(cx.ScalarNode{
				data_type: .decimal_type
				value:     cx.sv_string(pdf_num(pdf_text_width(s, font, size)))
			})
		}
		else {
			return none
		}
	}
}

fn pdf_scalar_text(n cx.Node) ?string {
	if n.is_text_node() {
		return n.text_node().value
	}
	if n.is_scalar_node() {
		return pdf_scalar_str(n)
	}
	return none
}

fn pdf_scalar_str(n cx.Node) string {
	if n.scalar_kind() == .bytes_type {
		return scalar_text(n, n.scalar_value())
	}
	return cx.scalar_value_str_public(n.scalar_value())
}
