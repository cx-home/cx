module fabric

import cx

// fabric_publish_scan.v — https://github.com/cx-home/cx-platform-connector/issues/55 F1, the
// 1 KB publish part. A served publish's request text was parsed whole on its reader
// (fs_pre_parse -> cx.parse: ~3.3 us of a 1 KB row's daemon time on box-p, L1's b1 sample) to
// build a node the turn reads its stream and event from. A publish of ONE plain shape, byte for
// byte as the client's renderer writes it, is read by a scan that builds the node the parser
// builds; anything else answers none and is parsed as before:
//
//   [publish stream=S [event E]]
//   E = [name( aname='plain*')*( item)*]       names [a-z][a-z0-9_-]*, at most fs_pscan_depth deep
//   item = E | :name(.name)* | 'plain*' | word    an atom; a quoted run (no doubled quote); a
//                                                letter-led word of ident parts that does not
//                                                auto-type, the body's last item
//   S = letter-led word of ident parts that does not auto-type | 'plain*'
//
// one space where a space stands, nothing before or after. A plain byte is fs_scan_plain_byte's
// (printable ASCII with nothing for the reader to decode), so a quoted value is the octets
// between its quotes. fabric_publish_scan_test.v holds the node to the parser's over a corpus.

const fs_pscan_depth = 8

struct FsPubScan {
	t string
mut:
	i int
}

// fs_scan_publish — the request document of a publish of the scan's shape, or none
fn fs_scan_publish(t string) ?&cx.Document {
	if t.len < 30 || !t.starts_with('[publish stream=') {
		return none
	}
	mut s := FsPubScan{
		t: t
		i: 16
	}
	stream := s.attr_value(true)?
	if !s.lit(' [event ') {
		return none
	}
	ev := s.elem(0)?
	if !s.lit(']]') || s.i != t.len {
		return none
	}
	return &cx.Document{
		elements: [
			cx.mk_element(cx.Element{
				name:  'publish'
				attrs: [cx.Attribute{
					name:  'stream'
					value: cx.sv_of(stream)
				}]
				items: [
					cx.mk_element(cx.Element{
						name:  'event'
						items: [ev]
					}),
				]
			}),
		]
	}
}

@[inline]
fn (mut s FsPubScan) lit(l string) bool {
	if s.t.len - s.i < l.len || unsafe { vmemcmp(s.t.str + s.i, l.str, l.len) } != 0 {
		return false
	}
	s.i += l.len
	return true
}

// name — [a-z][a-z0-9_-]* at the scan's place
@[direct_array_access]
fn (mut s FsPubScan) name() ?string {
	from := s.i
	if s.i >= s.t.len || s.t[s.i] < `a` || s.t[s.i] > `z` {
		return none
	}
	s.i++
	for s.i < s.t.len {
		c := s.t[s.i]
		if (c >= `a` && c <= `z`) || (c >= `0` && c <= `9`) || c == `-` || c == `_` {
			s.i++
		} else {
			break
		}
	}
	return s.t[from..s.i]
}

// quoted — the octets of a `'plain*'` run, the scan past its closing quote
@[direct_array_access]
fn (mut s FsPubScan) quoted() ?string {
	if s.i >= s.t.len || s.t[s.i] != `'` {
		return none
	}
	from := s.i + 1
	mut k := from
	tbl := fs_scan_tbl
	for k < s.t.len && tbl[s.t[k]] & 1 == 1 {
		k++
	}
	// the run ends at its quote, and a quote right after it would be a doubled one
	if k >= s.t.len || s.t[k] != `'` || (k + 1 < s.t.len && s.t[k + 1] == `'`) {
		return none
	}
	s.i = k + 1
	return s.t[from..k]
}

// attr_value — an attribute's string: a quoted run, or (`bare`) a letter-led word of ident
// parts ([A-Za-z][A-Za-z0-9_-]*: a stream the client names `pc55p14b1A1b`) that does not auto-type
@[direct_array_access]
fn (mut s FsPubScan) attr_value(bare bool) ?string {
	if s.i < s.t.len && s.t[s.i] == `'` {
		return s.quoted()
	}
	if !bare || s.i >= s.t.len || !s.t[s.i].is_letter() {
		return none
	}
	from := s.i
	for s.i < s.t.len {
		c := s.t[s.i]
		if c.is_letter() || c.is_digit() || c == `_` || c == `-` {
			s.i++
		} else {
			break
		}
	}
	v := s.t[from..s.i]
	if cx.cx_would_autotype(v) {
		return none
	}
	return v
}

// elem — one element of the scan's shape, as the parser builds it
@[direct_array_access]
fn (mut s FsPubScan) elem(depth int) ?cx.Node {
	if depth >= fs_pscan_depth || !s.lit('[') {
		return none
	}
	name := s.name()?
	mut attrs := []cx.Attribute{}
	mut items := []cx.Node{}
	for {
		if s.i >= s.t.len {
			return none
		}
		if s.t[s.i] == `]` {
			s.i++
			break
		}
		if s.t[s.i] != ` ` || s.i + 1 >= s.t.len {
			return none
		}
		s.i++
		c := s.t[s.i]
		if c == `[` {
			items << s.elem(depth + 1)?
		} else if c == `:` {
			s.i++
			from := s.i
			s.name()?
			for s.i < s.t.len && s.t[s.i] == `.` {
				s.i++
				s.name()?
			}
			items << cx.mk_atom(s.t[from..s.i]) or { return none }
		} else if c == `'` {
			// a quoted run is the parser's text node only as the body's one item; two or more
			// discrete values read as strings ([m 'one' 'two']), so any other body is parsed
			q := s.quoted()?
			if items.len > 0 || s.i >= s.t.len || s.t[s.i] != `]` {
				return none
			}
			items << cx.mk_text(q)
		} else if items.len == 0 && s.bare_run_ends() {
			// a bare run that is the body's one item: a word of ident parts that does not
			// auto-type, as the renderer writes a plain string ('x' 1,024 times: L1's b1 row);
			// after another item the parser keeps the run as body prose ([m [n] xx]), so it is parsed
			from := s.i
			for s.t[s.i] != `]` {
				s.i++
			}
			v := s.t[from..s.i]
			if cx.cx_would_autotype(v) {
				return none
			}
			items << cx.mk_text(v)
		} else {
			// an attribute: before every item
			if items.len > 0 {
				return none
			}
			an := s.name()?
			if !s.lit('=') {
				return none
			}
			attrs << cx.Attribute{
				name:  an
				value: cx.sv_of(s.attr_value(false)?)
			}
		}
	}
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	})
}

// bare_run_ends — at the scan's place a letter-led run of ident parts ([A-Za-z0-9_-]) that the
// element's `]` ends
@[direct_array_access]
fn (s &FsPubScan) bare_run_ends() bool {
	if s.i >= s.t.len || !s.t[s.i].is_letter() {
		return false
	}
	mut k := s.i
	for k < s.t.len {
		c := s.t[k]
		if c.is_letter() || c.is_digit() || c == `_` || c == `-` {
			k++
		} else {
			return c == `]`
		}
	}
	return false
}
