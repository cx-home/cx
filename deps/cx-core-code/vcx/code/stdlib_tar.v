module code

import cx

// stdlib_tar.v — native primitives backing the cx-stdlib/tar module
// (spec/03-approved/stdlib/tar.md; RULED: T-1…T-9 —
// ledger/rulings_2026_08_29_tar_module_1084.md, #1084). A tar archive
// codec over the CXDM `bytes` scalar: pack / unpack / entries / extract,
// pure, no I/O.
//
// There are no tar.gz primitives here (T-2): that is bytes:gzip composed
// with these verbs, and a wrapper would add surface without capability.
//
// THE REFUSAL RULE, which every error path below is classified by
// (inherited from #1100): malformed vs unsupported tracks WHOSE FAULT IT
// IS. A device entry is a valid tar record this codec declines →
// UNSUPPORTED. A header whose checksum fails, or a payload running past
// the buffer, is a broken file → MALFORMED. Anything a conformant archive
// cannot produce is malformed; there is no third category.

// CXER codes per spec/03-approved/stdlib/tar.md §6 (band 5500–5599 = tar).
const tar_err_malformed   = 'cx-err:CXER5500'
const tar_err_unsupported = 'cx-err:CXER5501'
const tar_err_not_found   = 'cx-err:CXER5502'
const tar_err_entry       = 'cx-err:CXER5503'
const tar_err_length      = 'cx-err:CXER5504'

const tar_block = 512

// 2^32-1 — the bytes-scalar ceiling (bytes.md §2), the same physics zip
// hits: the result IS a bytes value.
const tar_u32_ceiling = i64(4294967295)

// ── dispatch ────────────────────────────────────────────────────────────────

fn tar_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'tar-pack' {
			if args.len != 1 { return none }
			return tar_pack(args[0])
		}
		'tar-unpack' {
			if args.len != 1 { return none }
			b := arg_bytes(args[0]) or { return none }
			return tar_unpack(b)
		}
		'tar-entries' {
			if args.len != 1 { return none }
			b := arg_bytes(args[0]) or { return none }
			return tar_entries(b)
		}
		'tar-extract' {
			if args.len != 2 { return none }
			b := arg_bytes(args[0]) or { return none }
			nm := arg_string(args[1]) or { return none }
			return tar_extract(b, nm)
		}
		else {
			return none
		}
	}
}

// ── header field encode / decode ────────────────────────────────────────────

// tar_put_str writes a NUL-padded fixed-width field.
fn tar_put_str(mut h []u8, off int, width int, s string) {
	for i, c in s.bytes() {
		if i >= width {
			break
		}
		h[off + i] = c
	}
}

// tar_put_octal writes the classic "octal digits, NUL-terminated" numeric
// field: width-1 digits, zero-padded, then a NUL.
fn tar_put_octal(mut h []u8, off int, width int, v i64) {
	digits := width - 1
	mut s := ''
	mut n := v
	for _ in 0 .. digits {
		s = '${n & 7}' + s
		n = n >> 3
	}
	tar_put_str(mut h, off, digits, s)
	h[off + digits] = 0
}

// tar_read_str reads a NUL-terminated fixed-width field.
fn tar_read_str(b []u8, off int, width int) string {
	mut end := off
	for end < off + width && b[end] != 0 {
		end++
	}
	return b[off..end].bytestr()
}

// tar_read_octal parses a numeric header field. Historic tars pad with
// spaces, terminate with NUL or space, or — for values beyond the octal
// width — set the high bit of byte 0 and encode base-256. All three are
// real and all three appear in archives, so all three are read.
fn tar_read_octal(b []u8, off int, width int) !i64 {
	if b[off] & 0x80 != 0 {
		// GNU base-256. The remaining bytes are a big-endian magnitude.
		mut v := i64(b[off] & 0x7f)
		for i := 1; i < width; i++ {
			if v > (i64(1) << 55) {
				return error('${tar_err_length}|tar: a base-256 numeric field exceeds the representable range')
			}
			v = (v << 8) | i64(b[off + i])
		}
		return v
	}
	mut v := i64(0)
	mut saw := false
	for i := 0; i < width; i++ {
		c := b[off + i]
		if c == 0 || c == ` ` {
			if saw {
				break
			}
			continue
		}
		if c < `0` || c > `7` {
			return error('${tar_err_malformed}|tar: numeric header field is not valid octal')
		}
		v = v * 8 + i64(c - `0`)
		saw = true
	}
	if !saw {
		return 0
	}
	return v
}

// tar_checksum returns the (unsigned, signed) header checksums. The
// checksum field itself counts as eight spaces. BOTH are computed because
// implementations genuinely disagree on whether the bytes are summed as
// signed chars, and archives of both kinds exist (T-7).
fn tar_checksum(b []u8, off int) (i64, i64) {
	mut uns := i64(0)
	mut sgn := i64(0)
	for i in 0 .. tar_block {
		v := if i >= 148 && i < 156 { u8(` `) } else { b[off + i] }
		uns += i64(v)
		sgn += i64(i8(v))
	}
	return uns, sgn
}

fn tar_err_node(e IError) cx.Node {
	msg := e.msg()
	if idx := msg.index('|') {
		return mk_err(msg[..idx], msg[idx + 1..])
	}
	return mk_err(tar_err_malformed, msg)
}

// ── entry model helpers (the eval-time envelopes; see stdlib_zip.v) ─────────

fn tar_map(keys []string, vals []cx.Node) cx.Node {
	mut entries := []cx.MapEntry{cap: keys.len}
	for i, k in keys {
		entries << cx.mk_entry(k, vals[i])
	}
	return cx.mk_map(entries)
}

fn tar_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

fn tar_arg_entries(n cx.Node) ?[]cx.Node {
	match n.kind() {
		.sequence_node { return n.sequence_node().items }
		.array_node { return n.array_items() }
		.iterator_node { return iterate(n) }
		.map_node { return [n] }
		.element {
			n_el := n.element()
			if n_el.name == '__cx_seq__' || n_el.name == '__cx_arr__' || n_el.name == ''
				|| n_el.name == 'sequence' || n_el.name == 'array' {
				return n_el.items
			}
			return none
		}
		else { return none }
	}
}

// tar_name_ok is §2 pack name hygiene, carried over from zip's Z-5.
fn tar_name_ok(name string) bool {
	if name.len == 0 || name.starts_with('/') || name.contains('\\') {
		return false
	}
	for seg in name.split('/') {
		if seg == '..' {
			return false
		}
	}
	return true
}

// tar_atom reads a `type` value written as an atom (`:directory`) or a
// string, without the sigil. Two spellings the READER produces for one
// authored token — not two supported input shapes.
fn tar_atom(s string) string {
	if s.starts_with(':') {
		return s[1..]
	}
	return s
}

// typeflag <-> the §2 `type` atom.
fn tar_typeflag_for(t string) ?u8 {
	match t {
		'file' { return u8(`0`) }
		'hardlink' { return u8(`1`) }
		'symlink' { return u8(`2`) }
		'directory' { return u8(`5`) }
		else { return none }
	}
}

// ── pack (§3, §4) ───────────────────────────────────────────────────────────

struct TarEntry {
	name     string
	data     []u8
	mtime    i64
	mode     i64
	typeflag u8
	link     string
}

// tar_split_ustar splits a path into the ustar (prefix, name) pair when it
// fits, so the common long-ish path still needs no pax header.
fn tar_split_ustar(name string) ?(string, string) {
	if name.len <= 100 {
		return '', name
	}
	// The split falls on a `/` with prefix <= 155 and remainder <= 100, so
	// the cut index must lie in [len-101, 155]. Search DOWNWARD from the
	// upper bound: the longest prefix that fits is the conventional split,
	// and searching from the lower bound (the first cut of this) never
	// reaches a separator that sits late in the path.
	mut hi := if name.len - 1 < 155 { name.len - 1 } else { 155 }
	lo := if name.len - 101 > 0 { name.len - 101 } else { 0 }
	mut cut := -1
	for i := hi; i >= lo; i-- {
		if name[i] == `/` && i > 0 {
			cut = i
			break
		}
	}
	if cut < 0 {
		return none
	}
	return name[..cut], name[cut + 1..]
}

// tar_pax_records renders the extended-header payload. Records are emitted
// in a FIXED order with fixed content — that is what keeps §4 determinism
// true in the pax case, and it is normative (T-3), not a detail.
fn tar_pax_records(path string) []u8 {
	mut out := []u8{}
	// "%d %s=%s\n", where %d counts ITSELF — so the length is a fixed point.
	body := 'path=' + path + '\n'
	mut n := body.len + 2
	for {
		total := body.len + n.str().len + 1
		if total == n {
			break
		}
		n = total
	}
	out << '${n} ${body}'.bytes()
	return out
}

fn tar_write_header(mut out []u8, e TarEntry, name string, prefix string, size i64) {
	mut h := []u8{len: tar_block}
	tar_put_str(mut h, 0, 100, name)
	tar_put_octal(mut h, 100, 8, e.mode & 0o7777777)
	tar_put_octal(mut h, 108, 8, 0)
	tar_put_octal(mut h, 116, 8, 0)
	tar_put_octal(mut h, 124, 12, size)
	tar_put_octal(mut h, 136, 12, e.mtime)
	h[156] = e.typeflag
	tar_put_str(mut h, 157, 100, e.link)
	tar_put_str(mut h, 257, 6, 'ustar')
	h[263] = u8(`0`)
	h[264] = u8(`0`)
	tar_put_str(mut h, 345, 155, prefix)
	// The checksum field counts as spaces while summing, then holds
	// "%06o\0 " — the spelling every reader accepts.
	for i in 148 .. 156 {
		h[i] = u8(` `)
	}
	uns, _ := tar_checksum(h, 0)
	tar_put_octal(mut h, 148, 7, uns)
	h[154] = 0
	h[155] = u8(` `)
	out << h
}

fn tar_write_payload(mut out []u8, data []u8) {
	out << data
	rem := data.len % tar_block
	if rem != 0 {
		out << []u8{len: tar_block - rem}
	}
}

fn tar_pack(entries_arg cx.Node) cx.Node {
	items := tar_arg_entries(entries_arg) or {
		return mk_err(tar_err_entry, 'tar/pack: entries must be a sequence of maps')
	}
	mut packed := []TarEntry{cap: items.len}
	mut seen := map[string]bool{}
	mut total := i64(0)
	for i, item in items {
		if !item.is_map_node() {
			return mk_err(tar_err_entry, 'tar/pack: entry ${i + 1} is not a map')
		}
		m := item
		name_node := m.map_get('name') or {
			return mk_err(tar_err_entry, 'tar/pack: entry ${i + 1} has no "name"')
		}
		name := arg_string(name_node) or {
			return mk_err(tar_err_entry, 'tar/pack: entry ${i + 1}: "name" must be a string')
		}
		if !tar_name_ok(name) {
			return mk_err(tar_err_entry,
				'tar/pack: entry ${i + 1}: unsafe name "${name}" (empty, absolute, "..", or backslash)')
		}
		if name in seen {
			return mk_err(tar_err_entry, 'tar/pack: duplicate entry name "${name}"')
		}
		seen[name] = true
		mut kind := 'file'
		if tn := m.map_get('type') {
			kind = tar_atom(arg_string(tn) or {
				return mk_err(tar_err_entry, 'tar/pack: entry "${name}": "type" must be an atom or string')
			})
		}
		flag := tar_typeflag_for(kind) or {
			return mk_err(tar_err_entry,
				'tar/pack: entry "${name}": type must be :file, :directory, :symlink or :hardlink, got "${kind}"')
		}
		mut link := ''
		if ln := m.map_get('link-target') {
			link = arg_string(ln) or {
				return mk_err(tar_err_entry, 'tar/pack: entry "${name}": "link-target" must be a string')
			}
		}
		if (kind == 'symlink' || kind == 'hardlink') && link == '' {
			return mk_err(tar_err_entry,
				'tar/pack: entry "${name}": a :${kind} needs a "link-target"')
		}
		if kind !in ['symlink', 'hardlink'] && link != '' {
			return mk_err(tar_err_entry,
				'tar/pack: entry "${name}": "link-target" is meaningless on a :${kind}')
		}
		mut data := []u8{}
		if dn := m.map_get('data') {
			data = arg_bytes(dn) or {
				return mk_err(tar_err_entry, 'tar/pack: entry "${name}": "data" must be bytes')
			}
		}
		if kind != 'file' && data.len > 0 {
			return mk_err(tar_err_entry,
				'tar/pack: entry "${name}": a :${kind} carries no payload')
		}
		mut mtime := i64(0)
		if tn := m.map_get('mtime-unix') {
			mtime = arg_int(tn) or {
				return mk_err(tar_err_entry, 'tar/pack: entry "${name}": "mtime-unix" must be an int')
			}
		}
		mut mode := i64(0)
		if mn := m.map_get('mode') {
			mode = arg_int(mn) or {
				return mk_err(tar_err_entry, 'tar/pack: entry "${name}": "mode" must be an int')
			}
			if mode < 0 || mode > 0o7777777 {
				return mk_err(tar_err_entry,
					'tar/pack: entry "${name}": "mode" out of range, got ${mode}')
			}
		}
		packed << TarEntry{
			name:     name
			data:     data
			mtime:    mtime
			mode:     mode
			typeflag: flag
			link:     link
		}
		total += i64(tar_block) + i64(((data.len + tar_block - 1) / tar_block) * tar_block)
	}
	if total + 2 * tar_block > tar_u32_ceiling {
		return mk_err(tar_err_length, 'tar/pack: archive would exceed the 2^32-1 bytes ceiling')
	}
	mut out := []u8{cap: int(total) + 2 * tar_block}
	for e in packed {
		prefix, short := tar_split_ustar(e.name) or {
			// §4 (T-3): pax ONLY when ustar cannot represent the field.
			// The header name is fixed, never pid-derived, so the archive
			// stays a pure function of its input.
			recs := tar_pax_records(e.name)
			pax := TarEntry{
				name:     'PaxHeaders.0/pax'
				mtime:    e.mtime
				typeflag: u8(`x`)
			}
			tar_write_header(mut out, pax, pax.name, '', i64(recs.len))
			tar_write_payload(mut out, recs)
			// The ustar name field still carries a truncated path; readers
			// that ignore pax get a usable, if shortened, name.
			tar_write_header(mut out, e, e.name[..100], '', i64(e.data.len))
			tar_write_payload(mut out, e.data)
			continue
		}
		tar_write_header(mut out, e, short, prefix, i64(e.data.len))
		tar_write_payload(mut out, e.data)
	}
	out << []u8{len: 2 * tar_block}
	return bytes_node(out)
}

// ── read side (§3, §5) ──────────────────────────────────────────────────────

struct TarRecord {
	name     string
	link     string
	mtime    i64
	mode     i64
	size     i64
	typeflag u8
	offset   int // payload start
}

// tar_pax_path pulls `path=` out of an extended-header payload. A record
// is "<len> <key>=<value>\n" where <len> counts itself.
fn tar_pax_path(payload []u8) !string {
	mut i := 0
	for i < payload.len {
		mut j := i
		for j < payload.len && payload[j] != ` ` {
			j++
		}
		if j >= payload.len {
			return error('${tar_err_malformed}|tar: pax record has no length prefix')
		}
		len_s := payload[i..j].bytestr()
		n := len_s.int()
		if n <= 0 || i + n > payload.len {
			return error('${tar_err_malformed}|tar: pax record length ${len_s} does not fit the header payload')
		}
		kv := payload[j + 1..i + n].bytestr().trim_right('\n')
		if kv.starts_with('path=') {
			return kv[5..]
		}
		i += n
	}
	return ''
}

// tar_walk decodes the archive into records, applying pax and GNU
// long-name entries to the header that follows them.
fn tar_walk(b []u8) ![]TarRecord {
	mut out := []TarRecord{}
	mut pending_name := ''
	mut pending_link := ''
	mut pos := 0
	for pos + tar_block <= b.len {
		// Two zero blocks end the archive; one is a truncated tail.
		mut zero := true
		for i in 0 .. tar_block {
			if b[pos + i] != 0 {
				zero = false
				break
			}
		}
		if zero {
			return out
		}
		uns, sgn := tar_checksum(b, pos)
		want := tar_read_octal(b, pos + 148, 8)!
		if want != uns && want != sgn {
			return error('${tar_err_malformed}|tar: header checksum ${want} matches neither the unsigned (${uns}) nor the signed (${sgn}) sum')
		}
		size := tar_read_octal(b, pos + 124, 12)!
		if size < 0 {
			return error('${tar_err_malformed}|tar: negative entry size')
		}
		flag := b[pos + 156]
		data_at := pos + tar_block
		if i64(data_at) + size > i64(b.len) {
			return error('${tar_err_malformed}|tar: entry payload runs past the end of the archive')
		}
		padded := int(((size + i64(tar_block) - 1) / i64(tar_block)) * i64(tar_block))
		match flag {
			`x` {
				// pax extended header — applies to the NEXT entry.
				pending_name = tar_pax_path(b[data_at..data_at + int(size)])!
				pos = data_at + padded
				continue
			}
			`g` {
				return error('${tar_err_unsupported}|tar: a global pax header (typeflag g) is a valid record this codec does not apply')
			}
			`L` {
				pending_name = b[data_at..data_at + int(size)].bytestr().trim_right('\x00')
				pos = data_at + padded
				continue
			}
			`K` {
				pending_link = b[data_at..data_at + int(size)].bytestr().trim_right('\x00')
				pos = data_at + padded
				continue
			}
			`S` {
				return error('${tar_err_unsupported}|tar: sparse entries are a valid tar feature this codec does not decode')
			}
			`3`, `4`, `6` {
				return error('${tar_err_unsupported}|tar: character-device, block-device and FIFO entries are valid records this codec declines')
			}
			else {}
		}
		// ustar name/prefix, unless a pax or GNU header already named it.
		mut name := tar_read_str(b, pos, 100)
		prefix := tar_read_str(b, pos + 345, 155)
		if prefix != '' {
			name = prefix + '/' + name
		}
		if pending_name != '' {
			name = pending_name
			pending_name = ''
		}
		mut link := tar_read_str(b, pos + 157, 100)
		if pending_link != '' {
			link = pending_link
			pending_link = ''
		}
		if name == '' {
			return error('${tar_err_malformed}|tar: entry header carries no name')
		}
		out << TarRecord{
			name:     name
			link:     link
			mtime:    tar_read_octal(b, pos + 136, 12)!
			mode:     tar_read_octal(b, pos + 100, 8)!
			size:     size
			typeflag: flag
			offset:   data_at
		}
		pos = data_at + padded
	}
	return out
}

// tar_type_atom maps a typeflag to the §2 `type` value. '\0' and '7' are
// historic spellings of a regular file.
fn tar_type_atom(flag u8) string {
	match flag {
		`1` { return 'hardlink' }
		`2` { return 'symlink' }
		`5` { return 'directory' }
		else { return 'file' }
	}
}

fn tar_entry_map(r TarRecord, data_key bool, b []u8) !cx.Node {
	kind := tar_type_atom(r.typeflag)
	mut keys := ['name']
	mut vals := [bytes_string_node(r.name)]
	if data_key {
		if r.size > tar_u32_ceiling {
			return error('${tar_err_length}|tar: entry "${r.name}" size ${r.size} exceeds the 2^32-1 bytes-scalar ceiling')
		}
		keys << 'data'
		vals << bytes_node(b[r.offset..r.offset + int(r.size)].clone())
	} else {
		keys << 'size'
		vals << bytes_int_node(r.size)
	}
	keys << 'mtime-unix'
	vals << bytes_int_node(r.mtime)
	keys << 'type'
	vals << bytes_string_node(kind)
	if r.mode != 0 {
		keys << 'mode'
		vals << bytes_int_node(r.mode)
	}
	if r.link != '' {
		keys << 'link-target'
		vals << bytes_string_node(r.link)
	}
	return tar_map(keys, vals)
}

fn tar_unpack(b []u8) cx.Node {
	recs := tar_walk(b) or { return tar_err_node(err) }
	mut items := []cx.Node{cap: recs.len}
	for r in recs {
		items << tar_entry_map(r, true, b) or { return tar_err_node(err) }
	}
	return tar_seq(items)
}

fn tar_entries(b []u8) cx.Node {
	recs := tar_walk(b) or { return tar_err_node(err) }
	mut items := []cx.Node{cap: recs.len}
	for r in recs {
		items << tar_entry_map(r, false, b) or { return tar_err_node(err) }
	}
	return tar_seq(items)
}

fn tar_extract(b []u8, name string) cx.Node {
	recs := tar_walk(b) or { return tar_err_node(err) }
	for r in recs {
		if r.name == name {
			if r.size > tar_u32_ceiling {
				return mk_err(tar_err_length,
					'tar/extract: entry "${name}" size ${r.size} exceeds the 2^32-1 bytes-scalar ceiling')
			}
			return bytes_node(b[r.offset..r.offset + int(r.size)].clone())
		}
	}
	return mk_err(tar_err_not_found, 'tar/extract: no entry named "${name}"')
}
