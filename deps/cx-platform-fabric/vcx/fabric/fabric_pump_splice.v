module fabric

import cx
import store
import code { BusPattern, bus_attr, bus_attr_int, bus_int, bus_str, el_attr_str, render_canonical, xsp_frame_octets, xsp_type_code_of }
import strings

// fabric_pump_splice.v — https://github.com/cx-home/cx-platform-fabric/issues/33 slice B: the
// served pump sends the text the journal holds, and every received `[entry]` carries its
// payload's byte count.
//
// The journal's run lane keeps each payload's strict-canonical text. An `event` frame is the
// entry's canonical text, `[entry seq=… … hash=… bytes=… [event <payload>]]`, so where the
// stored text IS what the renderer would write for the event, the frame is the head attributes
// written directly and that text between them: no hydrated node, no render_canonical a row
// (it was most of the pump's ~5.6 us a 1 KB row).
//
// The two writers differ in places: a body of child elements only is several lines in the
// stored text and one in a frame; the renderer quotes a dotted or slashed attribute value the
// canonical text leaves bare; the canonical text trims an instant's fraction, sorts a map's
// keys and quotes an untyped integer. So a row is spliced only where the stored text is shown
// to be the rendering — against the kept event where the frame keeps one (mem://), by the
// text's own class where the event would be parsed from it (file://) — and any other row is
// rendered as before. A subscription with a §9.1 policy, or a predicate pattern, is never spliced.

// a window shorter than this reads as before: the two one-entry reads that check a spliced
// window (its floor and its head) would cost more than the rows they save
const fs_splice_min = 4

// fab_event_bytes — the byte count of an event's serialized text ($cx:serialize's: the final
// LF counted), for an entry the run directory holds no text of
fn fab_event_bytes(event cx.Node) i64 {
	g_fab_event_emits++
	text := cx.codec_emit_node('cx', event, false) or { render_canonical(event) }
	if text.ends_with('\n') {
		return i64(text.len)
	}
	return i64(text.len) + 1
}

// fab_window_frames — the run frames of seqs lo..hi of the journal's stream, consecutive from
// `lo`, as far as its run directory holds them (none: a documents-mode, remote or group journal)
fn fab_window_frames(j &store.Journal, stream string, lo i64, hi i64) []store.JrnRunFrame {
	if j.group != '' || lo < 1 || hi < lo {
		return []store.JrnRunFrame{}
	}
	mut cuts := []int{}
	return store.jrn_run_frames_from(j.store_id, j.tenant, if stream == ':default' { '' } else { stream },
		int(lo), int(hi), mut cuts)
}

// fab_frames_of — the run frames of a read's entries, and the first one's seq
fn fab_frames_of(j &store.Journal, stream string, items []cx.Node) ([]store.JrnRunFrame, i64) {
	for it in items {
		if it.is_element() && it.element().name == 'entry' {
			lo := el_attr_str(*it.element(), 'seq').i64()
			return fab_window_frames(j, stream, lo, lo + i64(items.len) - 1), lo
		}
	}
	return []store.JrnRunFrame{}, i64(0)
}

// fab_entry_bytes — the byte count of `$cx:serialize` of entry `e`'s event: its run frame's text
// counted where `frames` (from `lo`) holds this very entry and that text is the serialized one,
// else the event serialized
fn fab_entry_bytes(e &cx.Element, seq i64, event cx.Node, frames []store.JrnRunFrame, lo i64, sid int) i64 {
	if n := fab_frame_bytes(e, seq, frames, lo) {
		return n
	}
	if n := fab_kept_bytes(e, sid) {
		return n
	}
	return fab_event_bytes(event)
}

// fab_kept_bytes — the count the append kept for entry `e`'s payload (store jrn_payload_bytes:
// an event over the run lane's bound that the node lane hashed, whose text is cx_emit_node's plus
// one LF); none where it kept none (https://github.com/cx-home/cx-platform-fabric/issues/36 L2)
fn fab_kept_bytes(e &cx.Element, sid int) ?i64 {
	if sid < 0 {
		return none
	}
	n := store.jrn_payload_bytes(sid, el_attr_str(*e, 'payload'))
	return if n > 0 { n } else { none }
}

// fab_frame_bytes — fab_entry_bytes from the run frame's text alone; none where `frames` holds
// no text of this entry that is its serialized one
fn fab_frame_bytes(e &cx.Element, seq i64, frames []store.JrnRunFrame, lo i64) ?i64 {
	i := seq - lo
	if i >= 0 && i < frames.len {
		f := unsafe { &frames[int(i)] }
		if f.payload != '' && f.hash == el_attr_str(*e, 'hash')
			&& (fs_splice_takes(f) || (isnil(f.node) && (f.text == '' || f.text == f.payload)
			&& fs_text_is_serialized(f.payload))) {
			return i64(f.payload.len)
		}
	}
	return none
}

// fs_entry_frame — the served frame of entry `e` (sent to subscription `sub_id`) and the entry
// it carries, with bytes=, written with the event written whole ONCE
// (https://github.com/cx-home/cx-platform-fabric/issues/36). Where the run frame's text gives
// bytes=, the entry is rendered (as before). Else the event's serialized text gives bytes= and,
// where the renderer is shown to write those very bytes for the event (FsLineMatch, compared in
// place), the frame is the entry's head as the renderer writes it, that text, and `]]` — the
// renderer's bytes with no second write of the event; any other entry is rendered.
fn fs_entry_frame(e &cx.Element, seq i64, event cx.Node, frames []store.JrnRunFrame, lo i64, sub_id int, sid int) ?(cx.Node, []u8) {
	if n := fab_frame_bytes(e, seq, frames, lo) {
		sent := fab_entry_with_bytes(e, n)
		g_fs_pump_renders++
		b := fs_text_frame_bytes('event', i64(sub_id), sent)?
		return sent, b
	}
	// the append kept the count: the frame's render is the one write (fabric#36 L2)
	if n := fab_kept_bytes(e, sid) {
		sent := fab_entry_with_bytes(e, n)
		g_fs_pump_renders++
		b := fs_text_frame_bytes('event', i64(sub_id), sent)?
		return sent, b
	}
	g_fab_event_emits++
	text := cx.codec_emit_node('cx', event, false) or { render_canonical(event) }
	body := if text.ends_with('\n') { text[..text.len - 1] } else { text }
	sent := fab_entry_with_bytes(e, i64(body.len) + 1)
	if sub_id >= 0 && e.items.len == 1 && e.items[0].is_element() && body.len > 0 {
		ev := e.items[0].element()
		if ev.name == 'event' && ev.attrs.len == 0 && ev.items.len == 1 && isnil(ev.meta)
			&& isnil(ev.table) {
			mut m := FsLineMatch{
				p: body.str
				n: body.len
			}
			if m.element(event) && m.at == m.n {
				head := render_canonical(cx.mk_element(cx.Element{
					name:  'entry'
					attrs: sent.element().attrs
				}))
				if head.len > 7 && head.starts_with('[entry ') && head.ends_with(']') {
					tcode := xsp_type_code_of('event')?
					mut b := strings.new_builder(head.len + body.len + 16)
					b.write_string(head[..head.len - 1])
					b.write_string(' [event ')
					b.write_string(body)
					b.write_string(']]')
					frame := xsp_frame_octets(tcode, u64(sub_id), '', false, false, b) or {
						return none
					}
					return sent, frame
				}
			}
		}
	}
	g_fs_pump_renders++
	b := fs_text_frame_bytes('event', i64(sub_id), sent)?
	return sent, b
}

// fs_text_is_serialized — a stored text (of any number of lines) the canonical passes wrote
// nothing in, so it is the event's serialized text byte for byte: they trim an instant's
// fraction, sort a map and quote an untyped number, so a text with a quote, a clock, a
// fraction or any byte outside the plain ones is not told. Asked only where the event is parsed from
// this text: a kept event may carry what the text drops (`[a::int 5]` is stored `[a 5]`)
@[direct_array_access]
fn fs_text_is_serialized(t string) bool {
	cls := fs_line_class
	for i in 0 .. t.len {
		c := t[i]
		if cls[c] == 1 {
			if (c == `:` || c == `.`) && i > 0 && i + 1 < t.len && t[i - 1].is_digit()
				&& t[i + 1].is_digit() {
				return false
			}
		} else if c !in [`[`, `]`, `=`, `\n`] {
			return false
		}
	}
	return true
}

// fab_entry_with_bytes is a received `[entry …]` carrying `bytes=N`, the byte count of
// `$cx:serialize` of its event (fabric.md §9): beside `attempts=`, outside the entry's hash, as that one is
fn fab_entry_with_bytes(e &cx.Element, n i64) cx.Node {
	mut attrs := []cx.Attribute{cap: e.attrs.len + 2}
	for a in e.attrs {
		if a.name != 'bytes' {
			attrs << a
		}
	}
	attrs << bus_attr_int('bytes', n)
	return cx.mk_element(cx.Element{
		name:  e.name
		attrs: attrs
		items: e.items
	})
}

// fs_splice_window — the records of a window read from the run directory's texts, from
// `lo` as far as each row's stored text is its rendering. Nothing where the window is short or
// is not the journal's own reads' answer: its first entry (the retained floor) and its last
// (the committed head) are read through the journal.
fn fs_splice_window(jelem cx.Node, j &store.Journal, stream string, pattern BusPattern, sub_id int, lo i64, frames []store.JrnRunFrame) []FsPumpRecord {
	mut out := []FsPumpRecord{}
	// an erasure anywhere in the process: the journal's reads decide what is erased
	if frames.len < fs_splice_min || sub_id < 0 || g_jrun_erased_n != 0 {
		return out
	}
	first := fs_entry_at(jelem, stream, lo) or { return out }
	last := fs_entry_at(jelem, stream, lo + i64(frames.len) - 1) or { return out }
	if el_attr_str(first, 'hash') != frames[0].hash
		|| el_attr_str(last, 'hash') != frames[frames.len - 1].hash {
		return out
	}
	tcode := xsp_type_code_of('event') or { return out }
	mut prev := el_attr_str(first, 'prev-hash')
	mut who := ''
	mut actor := ''
	mut authority := ''
	out = []FsPumpRecord{cap: frames.len}
	for i in 0 .. frames.len {
		f := unsafe { &frames[i] }
		hit := fs_splice_matches(pattern, f) or { break }
		if !hit {
			out << FsPumpRecord{
				seq: lo + i64(i)
			}
			prev = f.hash
			continue
		}
		if !fs_splice_takes(f) {
			break
		}
		if who == '' || f.actor != actor || f.authority != authority {
			actor, authority = f.actor, f.authority
			who = fs_head_attrs(j.tenant, stream, actor, authority)
		}
		seq := lo + i64(i)
		mut b := strings.new_builder(f.payload.len + who.len + f.ts.len + 3 * f.hash.len + 128)
		b.write_string('[entry seq=')
		b.write_decimal(seq)
		b.write_string(who)
		b.write_string(' ts=')
		fs_head_value(mut b, f.ts)
		b.write_string(' prev-hash=')
		fs_head_value(mut b, prev)
		b.write_string(' payload=')
		fs_head_value(mut b, f.payload_addr())
		b.write_string(' hash=')
		fs_head_value(mut b, f.hash)
		b.write_string(' bytes=')
		b.write_decimal(i64(f.payload.len))
		b.write_string(' [event ')
		// the stored text ends with the LF its address covers
		unsafe { b.write_ptr(f.payload.str, f.payload.len - 1) }
		b.write_string(']]')
		frame := xsp_frame_octets(tcode, u64(sub_id), '', false, false, b) or { break }
		out << FsPumpRecord{
			seq:     seq
			matched: true
			frame:   frame
		}
		prev = f.hash
	}
	return out
}

// fs_entry_at — entry `seq` of the stream, read through the journal (its lock, its head
// refresh, its retained floor), none where it answers none
fn fs_entry_at(jelem cx.Node, stream string, seq i64) ?cx.Element {
	r := store.journal_stdlib_builtin('journal-slice', [jelem, bus_int(seq), bus_int(seq),
		bus_str(stream)])?
	if !r.is_element() {
		return none
	}
	for it in r.element().items {
		if it.is_element() && it.element().name == 'entry' {
			return *it.element()
		}
	}
	return none
}

// fs_head_attrs — ` tenant=… stream=… actor=… authority=…`, the renderer's own bytes (the same
// for every row of one publisher)
fn fs_head_attrs(tenant string, stream string, actor string, authority string) string {
	mut attrs := [bus_attr('tenant', tenant)]
	if stream != '' && stream != ':default' {
		attrs << bus_attr('stream', stream)
	}
	attrs << bus_attr('actor', actor)
	attrs << bus_attr('authority', authority)
	s := render_canonical(cx.mk_element(cx.Element{
		name:  'e'
		attrs: attrs
	}))
	return s[2..s.len - 1]
}

// fs_head_value writes a chain attribute's value as the renderer writes it: a tagged digest
// bare where its hex starts with a letter (a QName) and quoted where it starts with a digit, a
// digit-led instant quoted, anything else by the renderer itself
fn fs_head_value(mut b strings.Builder, s string) {
	mut plain := s.len > 0 && s.len < 160
	mut colon := -1
	if plain {
		for i, c in s {
			if c == `:` {
				if colon < 0 {
					colon = i
				}
			} else if !(c.is_letter() || c.is_digit() || c == `-` || c == `.`) {
				plain = false
				break
			}
		}
	}
	if plain && s[0].is_digit() {
		b.write_u8(`'`)
		b.write_string(s)
		b.write_u8(`'`)
		return
	}
	if plain && colon > 0 && s.len - colon == 65 && !s.contains('.') && s.starts_with('sha2-256:') {
		if s[colon + 1].is_letter() {
			b.write_string(s)
		} else {
			b.write_u8(`'`)
			b.write_string(s)
			b.write_u8(`'`)
		}
		return
	}
	r := render_canonical(cx.mk_element(cx.Element{
		name:  'e'
		attrs: [bus_attr('v', s)]
	}))
	b.write_string(r[5..r.len - 1])
}

// fs_splice_matches — whether the subscription's pattern takes the frame's event, from the kept
// event or, where the frame keeps none, from its text: the head name, and the topic (the atom
// that is the first item of the body, else the head name). none: not told without the event
fn fs_splice_matches(pattern BusPattern, f &store.JrnRunFrame) ?bool {
	if f.erased != '' || pattern.kind == .pred {
		return none
	}
	if pattern.kind == .all {
		return true
	}
	if !isnil(f.node) {
		return fs_pattern_matches(pattern, *f.node)
	}
	t := f.payload
	if t.len < 4 || t[0] != `[` || !t[1].is_letter() {
		return none
	}
	mut e := 1
	for e < t.len && (t[e].is_letter() || t[e].is_digit() || t[e] == `-` || t[e] == `_`) {
		e++
	}
	if e >= t.len || t[e] !in [` `, `]`, `\n`] {
		return none
	}
	mut topic := t[1..e]
	if pattern.kind == .atom && t.contains(' :') {
		// `[do :topic …`: an atom right behind the head is the first item
		if t[e] != ` ` || t[e + 1] != `:` {
			return none
		}
		from := e + 2
		e = from
		for e < t.len && t[e] !in [` `, `]`, `\n`] {
			e++
		}
		topic = t[from..e]
	}
	if pattern.kind == .atom && pattern.glob {
		return topic == pattern.text || topic.starts_with(pattern.text + '.')
	}
	return topic == pattern.text
}

// fs_splice_takes — the frame's stored text, without its final LF, is the rendering of the
// event a read of it answers
fn fs_splice_takes(f &store.JrnRunFrame) bool {
	t := f.payload
	if f.erased != '' || t.len < 4 || t[0] != `[` || t[t.len - 1] != `\n` {
		return false
	}
	if !isnil(f.node) {
		mut m := FsLineMatch{
			p: t.str
			n: t.len - 1
		}
		return m.element(*f.node) && m.at == m.n
	}
	if f.text != '' && f.text != t {
		return false
	}
	return fs_line_is_rendering(t)
}

// FsLineMatch — a kept event walked beside the stored text: each piece the renderer would
// write compared in place, nothing built (a 1 KB body is one memcmp)
struct FsLineMatch {
	p &u8 = unsafe { nil }
	n int
mut:
	at int
}

@[inline]
fn (mut m FsLineMatch) byte_(c u8) bool {
	if m.at < m.n && unsafe { m.p[m.at] } == c {
		m.at++
		return true
	}
	return false
}

@[inline]
fn (mut m FsLineMatch) str_(s string) bool {
	if s.len > m.n - m.at || unsafe { vmemcmp(m.p + m.at, s.str, s.len) } != 0 {
		return false
	}
	m.at += s.len
	return true
}

// quoted — `'…'` around a string with nothing to escape in it
fn (mut m FsLineMatch) quoted(s string) bool {
	if !m.byte_(`'`) || !m.str_(s) || !m.byte_(`'`) {
		return false
	}
	for c in s {
		if c == `'` || c == `\\` || c < 0x20 || c == 0x7f {
			return false
		}
	}
	return true
}

fn (mut m FsLineMatch) element(n cx.Node) bool {
	if !n.is_element() {
		return false
	}
	e := n.element()
	if !isnil(e.meta) || !isnil(e.table) || e.name.len == 0 || !e.name[0].is_letter()
		|| e.name.starts_with('cx:') {
		return false
	}
	if !m.byte_(`[`) || !m.str_(e.name) {
		return false
	}
	for i in 0 .. e.attrs.len {
		a := unsafe { &e.attrs[i] }
		if !m.byte_(` `) {
			return false
		}
		dt := a.data_type() or { '' }
		if a.is_ref {
			return false
		}
		if dt != '' && dt != 'string' {
			// the renderer writes a typed attribute through the canonical writer
			if !m.str_(cx.cx_attr_scalar(*a)) {
				return false
			}
			continue
		}
		if !a.value.is_string() || !m.str_(a.name) || !m.byte_(`=`) {
			return false
		}
		s := a.value.string_value()
		if m.at < m.n && unsafe { m.p[m.at] } == `'` {
			if !m.quoted(s) {
				return false
			}
		} else if !fs_bare_value(s) || !m.str_(s) {
			return false
		}
	}
	for it in e.items {
		if !m.byte_(` `) {
			return false
		}
		match it.kind() {
			.element {
				if !m.element(it) {
					return false
				}
			}
			.text_node {
				if !m.run(it.text_node().value) {
					return false
				}
			}
			.scalar_node {
				k := it.scalar_kind()
				v := it.scalar_value()
				if k == .string_type && v.is_string() {
					if !m.run(v.string_value()) {
						return false
					}
				} else if k == .atom_type || k == .int_type || k == .bool_type {
					if !m.str_(render_canonical(it)) {
						return false
					}
				} else {
					return false
				}
			}
			else {
				return false
			}
		}
	}
	return m.byte_(`]`)
}

// run — a text run of a body: both writers spell it by the one rule (cx_text_body_string), so
// the same value reads the same bytes
fn (mut m FsLineMatch) run(s string) bool {
	if s.len == 0 {
		return false
	}
	if m.at < m.n && unsafe { m.p[m.at] } == `'` {
		return m.quoted(s)
	}
	return m.str_(s)
}

// fs_bare_value — a string the renderer leaves unquoted in an attribute: names joined by `:`
fn fs_bare_value(s string) bool {
	mut start := true
	for c in s {
		if start {
			if !c.is_letter() && c != `_` {
				return false
			}
			start = false
		} else if c == `:` {
			start = true
		} else if !(c.is_letter() || c.is_digit() || c == `-` || c == `_`) {
			return false
		}
	}
	return !start
}

// fs_line_class — per byte: 1 = a body byte both writers copy as it is
const fs_line_class = fs_line_class_make()

fn fs_line_class_make() []u8 {
	mut t := []u8{len: 256}
	for c in 0 .. 256 {
		b := u8(c)
		if b.is_letter() || b.is_digit() || b in [u8(` `), `-`, `_`, `.`, `/`, `:`, `;`, `!`, `%`, `+`] {
			t[c] = 1
		}
	}
	return t
}

// fs_line_is_rendering — a one-line stored text whose parse renders as itself: plain-named
// elements; attributes that are a bare name, a number or atom, or a quoted run with nothing
// escaped; bodies of plain bytes, quoted runs and child elements. A text outside this class
// may be its own rendering too; it is rendered.
@[direct_array_access]
fn fs_line_is_rendering(t string) bool {
	n := t.len - 1 // the final LF
	cls := fs_line_class
	mut i := 0
	mut depth := 0
	for i < n {
		c := t[i]
		if cls[c] == 1 {
			i++
			continue
		}
		if c == `[` {
			i++
			if i >= n || !t[i].is_letter() {
				return false
			}
			from := i
			for i < n && (t[i].is_letter() || t[i].is_digit() || t[i] == `-` || t[i] == `_` || t[i] == `.`) {
				i++
			}
			if i >= n || (t[i] != ` ` && t[i] != `]`) || i - from > 128 {
				return false
			}
			depth++
			continue
		}
		if c == `]` {
			depth--
			i++
			if depth == 0 {
				return i == n
			}
			continue
		}
		if c == `'` {
			i = fs_quoted_end(t, i, n)
			if i < 0 {
				return false
			}
			continue
		}
		if c == `=` {
			i++
			if i >= n {
				return false
			}
			if t[i] == `'` {
				i = fs_quoted_end(t, i, n)
				if i < 0 {
					return false
				}
			} else {
				from := i
				for i < n && t[i] != ` ` && t[i] != `]` {
					i++
				}
				if !fs_bare_attr(t[from..i]) {
					return false
				}
			}
			if i >= n || (t[i] != ` ` && t[i] != `]`) {
				return false
			}
			continue
		}
		return false
	}
	return false
}

// fs_quoted_end — past the closing quote of the run opening at `i`, or -1 (an escape, a
// control byte, or no end)
@[direct_array_access]
fn fs_quoted_end(t string, i int, n int) int {
	mut k := i + 1
	for k < n {
		c := t[k]
		if c == `'` {
			return k + 1
		}
		if c == `\\` || c < 0x20 || c == 0x7f {
			return -1
		}
		k++
	}
	return -1
}

// fs_bare_attr — a bare attribute value both writers leave bare: a name, an atom, or digits
// with at most one point between them
fn fs_bare_attr(v string) bool {
	if v.len == 0 {
		return false
	}
	if v[0] == `:` {
		return fs_bare_value(v[1..])
	}
	if !v[0].is_digit() {
		return fs_bare_value(v)
	}
	mut dot := false
	for i, c in v {
		if c == `.` && !dot && i + 1 < v.len {
			dot = true
		} else if !c.is_digit() {
			return false
		}
	}
	return true
}
