module code

import cx

// stdlib_ft_codec.v — ft.md §6 (cx-platform-store#39): an Index as bytes, so a
// store keeps its full-text index across opens. The bytes hold the build
// options, a term dictionary (most frequent term first, so the common terms
// take one byte), and per document its id, its slot stream as term numbers
// (0 = an elided slot) and each field — by its number in the Index's field
// list — as the run of the document's stream it equals (a field's text is
// part of the document's default text) or, when it is no such run, its own
// slot stream; removed
// documents stay in place, dead, so the positions of the live ones — which a
// store maps its documents to — survive. Positions, statistics and postings
// are derived on decode: the decoded Index answers every search exactly as
// the encoded one did.

const ft_codec_magic = 'CXFT2'

struct FtEnc {
mut:
	buf   []u8
	terms map[string]int
	order []string
}

fn (mut e FtEnc) uv(v u64) {
	mut x := v
	for x >= 0x80 {
		e.buf << u8(x & 0x7f) | 0x80
		x >>= 7
	}
	e.buf << u8(x)
}

fn (mut e FtEnc) text(s string) {
	e.uv(u64(s.len))
	e.buf << s.bytes()
}

fn (mut e FtEnc) term(t string) int {
	if t.len == 0 {
		return 0
	}
	if n := e.terms[t] {
		return n
	}
	e.order << t
	e.terms[t] = e.order.len
	return e.order.len
}

struct FtDec {
	buf []u8
mut:
	at int
}

fn (mut d FtDec) uv() !u64 {
	mut v := u64(0)
	mut sh := u32(0)
	for {
		if d.at >= d.buf.len || sh > 63 {
			return error('ft index bytes: truncated number at ${d.at}')
		}
		b := d.buf[d.at]
		d.at++
		v |= u64(b & 0x7f) << sh
		if b & 0x80 == 0 {
			return v
		}
		sh += 7
	}
	return v
}

fn (mut d FtDec) int() !int {
	v := d.uv()!
	if v > u64(max_i32) {
		return error('ft index bytes: number out of range at ${d.at}')
	}
	return int(v)
}

fn (mut d FtDec) text() !string {
	n := d.int()!
	if d.at + n > d.buf.len {
		return error('ft index bytes: truncated string at ${d.at}')
	}
	s := d.buf[d.at..d.at + n].bytestr()
	d.at += n
	return s
}

// slots reads a slot stream: its length, then each slot's term number
fn (mut d FtDec) slots(terms []string) ![]string {
	n := d.int()!
	mut out := []string{cap: n}
	for _ in 0 .. n {
		k := d.int()!
		if k >= terms.len {
			return error('ft index bytes: term ${k} past the dictionary')
		}
		out << terms[k]
	}
	return out
}

// ft_slots_run answers where `run` sits in `slots` as a contiguous run, looked
// for from `from` first and then from the start; -1 when it is no run of it
fn ft_slots_run(slots []string, run []string, from int) int {
	if run.len == 0 {
		return 0
	}
	for pass in 0 .. 2 {
		lo := if pass == 0 { from } else { 0 }
		hi := if pass == 0 { slots.len - run.len } else { from - 1 }
		for i := lo; i <= hi && i + run.len <= slots.len; i++ {
			if slots[i] != run[0] {
				continue
			}
			mut same := true
			for j in 1 .. run.len {
				if slots[i + j] != run[j] {
					same = false
					break
				}
			}
			if same {
				return i
			}
		}
	}
	return -1
}

// ft_index_encode answers the Index as bytes; none for an Index built from a
// custom tokenizer's streams (its pipeline is a function, not data).
pub fn ft_index_encode(idx_node cx.Node) ?[]u8 {
	idx := ft_index_of(idx_node) or { return none }
	if idx.custom_tok {
		return none
	}
	if !isnil(idx.compact) {
		return idx.ftc_encode()
	}
	// the dictionary in order of occurrence count, most frequent first, so
	// the common terms are one-byte numbers
	mut counts := map[string]int{}
	for di, d in idx.docs {
		if idx.dead[di] {
			continue
		}
		for t in d.slots {
			if t.len > 0 {
				counts[t]++
			}
		}
		for _, fslots in d.field_slots {
			for t in fslots {
				if t.len > 0 {
					counts[t]++
				}
			}
		}
	}
	mut by_count := counts.keys()
	// the comparing closure is released after the sort (fn_release, cx-core-code#330)
	by_count_cmp := fn [counts] (a &string, b &string) int {
		ca := counts[*a]
		cb := counts[*b]
		if ca != cb {
			return if ca > cb { -1 } else { 1 }
		}
		return if *a < *b { -1 } else if *a > *b { 1 } else { 0 }
	}
	by_count.sort_with_compare(by_count_cmp)
	fn_release(voidptr(by_count_cmp))
	mut b := FtEnc{}
	for t in by_count {
		b.term(t)
	}
	mut field_no := map[string]int{}
	for fi, f in idx.fields {
		field_no[f] = fi + 1
	}
	b.uv(u64(idx.docs.len))
	for di, d in idx.docs {
		if idx.dead[di] {
			b.uv(1)
			continue
		}
		b.uv(if d.own_id { u64(2) } else { u64(0) })
		if d.own_id {
			b.text(d.id)
		}
		b.uv(u64(d.slots.len))
		for t in d.slots {
			b.uv(u64(b.term(t)))
		}
		b.uv(u64(d.field_slots.len))
		mut from := 0
		for fname, fslots in d.field_slots {
			fno := field_no[fname] or { 0 }
			b.uv(u64(fno))
			if fno == 0 {
				b.text(fname)
			}
			// 1 + the run's start in the document's stream, then its length;
			// 0, then the field's own stream
			start := ft_slots_run(d.slots, fslots, from)
			if start >= 0 {
				b.uv(u64(start + 1))
				b.uv(u64(fslots.len))
				from = start + fslots.len
				continue
			}
			b.uv(0)
			b.uv(u64(fslots.len))
			for t in fslots {
				b.uv(u64(b.term(t)))
			}
		}
	}
	mut h := FtEnc{}
	h.buf << ft_codec_magic.bytes()
	h.text(idx.language)
	h.uv(if idx.case_sensitive { u64(1) } else { u64(0) })
	h.text(idx.stemmer)
	h.text(idx.stopwords_mode)
	h.uv(u64(idx.stopwords_set.len))
	for w, _ in idx.stopwords_set {
		h.text(w)
	}
	h.uv(u64(idx.min_token_len))
	h.uv(if idx.fields_auto { u64(1) } else { u64(0) })
	h.uv(u64(idx.fields.len))
	for f in idx.fields {
		h.text(f)
		h.uv(if f in idx.explicit { u64(1) } else { u64(0) })
	}
	h.uv(u64(b.order.len))
	for t in b.order {
		h.text(t)
	}
	h.buf << b.buf
	return h.buf
}

// ft_index_decode answers the Index the bytes hold, its positions,
// statistics and postings derived from the slot streams; malformed bytes
// are an error, never a partial Index.
pub fn ft_index_decode(bytes []u8) !cx.Node {
	if bytes.len >= ftc_codec_magic.len && bytes[..ftc_codec_magic.len].bytestr() == ftc_codec_magic {
		return ftc_decode(bytes)
	}
	if bytes.len < ft_codec_magic.len || bytes[..ft_codec_magic.len].bytestr() != ft_codec_magic {
		return error('ft index bytes: not an ft index')
	}
	mut d := FtDec{
		buf: bytes
		at:  ft_codec_magic.len
	}
	mut idx := &FtIndex{
		df: map[string]int{}
	}
	idx.language = d.text()!
	idx.case_sensitive = d.uv()! == 1
	idx.stemmer = d.text()!
	idx.stopwords_mode = d.text()!
	nsw := d.int()!
	for _ in 0 .. nsw {
		idx.stopwords_set[d.text()!] = true
	}
	idx.min_token_len = d.int()!
	idx.fields_auto = d.uv()! == 1
	nf := d.int()!
	for _ in 0 .. nf {
		f := d.text()!
		idx.fields << f
		idx.field_set[f] = true
		if d.uv()! == 1 {
			idx.explicit[f] = true
		}
	}
	nt := d.int()!
	mut terms := ['']
	for _ in 0 .. nt {
		terms << d.text()!
	}
	ndocs := d.int()!
	mut dead := []int{}
	for di in 0 .. ndocs {
		flag := d.uv()!
		mut fdoc := FtDoc{
			positions:    map[string][]int{}
			field_tokens: map[string][]string{}
			field_slots:  map[string][]string{}
		}
		if flag == 1 {
			dead << di
		} else {
			if flag == 2 {
				fdoc.own_id = true
				fdoc.id = d.text()!
			}
			fdoc.slots = d.slots(terms)!
			fdoc.tokens = ft_slots_compact(fdoc.slots)
			nfs := d.int()!
			for _ in 0 .. nfs {
				fno := d.int()!
				fname := if fno == 0 {
					d.text()!
				} else if fno <= idx.fields.len {
					idx.fields[fno - 1]
				} else {
					return error('ft index bytes: field ${fno} past the field list')
				}
				run := d.int()!
				fs := if run == 0 {
					d.slots(terms)!
				} else {
					n := d.int()!
					if run - 1 + n > fdoc.slots.len {
						return error('ft index bytes: a field run past its document')
					}
					fdoc.slots[run - 1..run - 1 + n].clone()
				}
				fdoc.field_slots[fname] = fs
				fdoc.field_tokens[fname] = ft_slots_compact(fs)
			}
		}
		idx.doc_append(mut fdoc)
	}
	if d.at != bytes.len {
		return error('ft index bytes: ${bytes.len - d.at} trailing bytes')
	}
	node := ft_index_element(ft_register(idx))
	for di in dead {
		ft_index_remove(node, di)
	}
	return node
}
