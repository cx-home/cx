module code

import cx
import compress.deflate
import hash.crc32

// stdlib_zip.v — native primitives backing the cx-stdlib/zip module
// (spec/03-approved/stdlib/zip.md; RULED: Z-1…Z-8 — ledger/rulings_2026_08_28_zip_module_1078.md,
// #1078 + #1095). A zip archive codec over the CXDM `bytes` scalar kind:
// pack / unpack / entries / extract / comment, pure, no I/O.
//
// Container format: PKWARE APPNOTE 6.3.10. Write side (§4 determinism):
// entry order preserved, general-purpose flags = UTF-8 bit only, versions
// fixed at 20 (45 on an archive that emits an EOCD64), sizes/CRC in the
// local header (no data descriptors), no extra fields, no comments. Read
// side (§5): decode drives from the central directory; zip64 is read
// natively, while encryption / methods ∉ {0, 8} / multi-disk refuse loudly
// with CXER5201 and structural violations with CXER5200.

// CXER codes per spec/03-approved/stdlib/zip.md §8 (band 5200–5299 = zip).
const zip_err_malformed   = 'cx-err:CXER5200'
const zip_err_unsupported = 'cx-err:CXER5201'
const zip_err_not_found   = 'cx-err:CXER5202'
const zip_err_entry       = 'cx-err:CXER5203'
const zip_err_crc         = 'cx-err:CXER5204'
const zip_err_length      = 'cx-err:CXER5205'

// 1980-01-01T00:00:00Z — the DOS timestamp epoch (§4).
const zip_dos_epoch_unix = i64(315532800)

// 2^32-1: zip32 field ceiling AND the bytes-scalar length ceiling (§6).
// Read side, the same value is the zip64 sentinel in a u32 field.
const zip_u32_ceiling = i64(4294967295)

// The zip32 EOCD entry-count field is a u16; more than this many entries
// forces an EOCD64 (§6).
const zip_u16_entry_ceiling = 65535

// Maximal EOCD span: 22-byte record + 65535-byte comment (§5).
const zip_eocd_scan_window = 65557

const zip_sig_lfh  = u32(0x04034b50)
const zip_sig_cdh  = u32(0x02014b50)
const zip_sig_eocd = u32(0x06054b50)
const zip_sig_z64_locator = u32(0x07064b50)
const zip_sig_z64_eocd = u32(0x06064b50)

// Version-made-by high byte 3 = unix — the host that gives the external
// attributes their permission-bit reading (§2, RULED: Z-8.2).
const zip_made_by_unix = u32(0x0314)

// ── dispatch ────────────────────────────────────────────────────────────────

fn zip_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'zip-pack' {
			if args.len != 1 { return none }
			return zip_pack(args[0])
		}
		'zip-unpack' {
			if args.len != 1 { return none }
			b := arg_bytes(args[0]) or { return none }
			return zip_unpack(b)
		}
		'zip-entries' {
			if args.len != 1 { return none }
			b := arg_bytes(args[0]) or { return none }
			return zip_entries(b)
		}
		'zip-extract' {
			if args.len != 2 { return none }
			b := arg_bytes(args[0]) or { return none }
			nm := arg_string(args[1]) or { return none }
			return zip_extract(b, nm)
		}
		'zip-comment' {
			if args.len != 1 { return none }
			b := arg_bytes(args[0]) or { return none }
			return zip_comment(b)
		}
		else {
			return none
		}
	}
}

// ── little-endian emit / read ───────────────────────────────────────────────

fn zip_put_u16(mut out []u8, v u32) {
	out << u8(v & 0xff)
	out << u8((v >> 8) & 0xff)
}

fn zip_put_u32(mut out []u8, v u32) {
	out << u8(v & 0xff)
	out << u8((v >> 8) & 0xff)
	out << u8((v >> 16) & 0xff)
	out << u8((v >> 24) & 0xff)
}

fn zip_put_u64(mut out []u8, v u64) {
	for i in 0 .. 8 {
		out << u8((v >> (8 * i)) & 0xff)
	}
}

fn zip_u16_at(b []u8, off int) u32 {
	return u32(b[off]) | (u32(b[off + 1]) << 8)
}

fn zip_u32_at(b []u8, off int) u32 {
	return u32(b[off]) | (u32(b[off + 1]) << 8) | (u32(b[off + 2]) << 16) | (u32(b[off + 3]) << 24)
}

fn zip_u64_at(b []u8, off int) u64 {
	mut v := u64(0)
	for i in 0 .. 8 {
		v |= u64(b[off + i]) << (8 * i)
	}
	return v
}

// zip_i64_bounded narrows a zip64 u64 field to the i64 the codec computes
// in. A value past that range cannot describe anything this process can
// address, so it is structural, not an "unsupported" capability gap.
fn zip_i64_bounded(v u64) !i64 {
	if v > u64(9223372036854775807) {
		return error('${zip_err_malformed}|zip: zip64 field exceeds the representable range')
	}
	return i64(v)
}

// ── DOS timestamp ↔ Unix seconds (UTC, no locale, §4) ───────────────────────

// zip_days_from_civil converts a proleptic-Gregorian UTC date to days since
// 1970-01-01 (Howard Hinnant's civil-days algorithm; branch-free, exact).
fn zip_days_from_civil(y_in int, m int, d int) i64 {
	y := if m <= 2 { y_in - 1 } else { y_in }
	era := (if y >= 0 { y } else { y - 399 }) / 400
	yoe := y - era * 400
	mp := (m + 9) % 12
	doy := (153 * mp + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return i64(era) * 146097 + i64(doe) - 719468
}

// zip_civil_from_days is the inverse: days since 1970-01-01 → (y, m, d).
fn zip_civil_from_days(z_in i64) (int, int, int) {
	z := z_in + 719468
	era := (if z >= 0 { z } else { z - 146096 }) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := int(yoe) + int(era) * 400
	doy := int(doe - (365 * yoe + yoe / 4 - yoe / 100))
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := if mp < 10 { mp + 3 } else { mp - 9 }
	return if m <= 2 { y + 1 } else { y }, m, d
}

// zip_unix_to_dos clamps to the DOS epoch, truncates to the 2-second DOS
// resolution, and returns (dos_time, dos_date) — both u16-valued.
fn zip_unix_to_dos(unix_in i64) (u32, u32) {
	mut unix := unix_in
	if unix < zip_dos_epoch_unix {
		unix = zip_dos_epoch_unix
	}
	days := if unix >= 0 { unix / 86400 } else { (unix - 86399) / 86400 }
	secs := int(unix - days * 86400)
	y, m, d := zip_civil_from_days(days)
	hh := secs / 3600
	mm := (secs % 3600) / 60
	ss := secs % 60
	dos_time := u32(hh) << 11 | u32(mm) << 5 | u32(ss / 2)
	dos_date := u32(y - 1980) << 9 | u32(m) << 5 | u32(d)
	return dos_time, dos_date
}

// zip_dos_to_unix reads DOS date/time fields back to Unix seconds (UTC).
fn zip_dos_to_unix(dos_time u32, dos_date u32) i64 {
	y := int((dos_date >> 9) & 0x7f) + 1980
	m := int((dos_date >> 5) & 0x0f)
	d := int(dos_date & 0x1f)
	hh := i64((dos_time >> 11) & 0x1f)
	mm := i64((dos_time >> 5) & 0x3f)
	ss := i64(dos_time & 0x1f) * 2
	return zip_days_from_civil(y, m, d) * 86400 + hh * 3600 + mm * 60 + ss
}

// ── entry-map helpers ───────────────────────────────────────────────────────
//
// Eval-time value envelopes (the csv module's convention, stdlib_csv.v):
//   sequence → Element{ name: '__cx_seq__', items: [...] }     (a, b, c)
//   map      → a map value (`cx.MapNode`), one `cx.MapEntry` per field   {k: v}
// `$entry/key` resolves via the ordinary path step.

// zip_map builds a map value from ordered (key, value) pairs.
fn zip_map(keys []string, vals []cx.Node) cx.Node {
	mut entries := []cx.MapEntry{cap: keys.len}
	for i, k in keys {
		entries << cx.mk_entry(k, vals[i])
	}
	return cx.mk_map(entries)
}

fn zip_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

// zip_arg_entries normalizes the pack argument to an entry list: a
// sequence / array of maps, or one bare map standing for the 1-sequence.
fn zip_arg_entries(n cx.Node) ?[]cx.Node {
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

// zip_name_ok enforces §2 pack name hygiene (empty / absolute / dot-dot /
// backslash are refused; duplicates are the caller's check).
fn zip_name_ok(name string) bool {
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

// ── pack (§3, §4, §6) ───────────────────────────────────────────────────────

struct ZipPackedEntry {
	name     string
	method   u32
	crc      u32
	csz      i64 // compressed size
	usz      i64 // uncompressed size (`usize` is a reserved V type name)
	dos_time u32
	dos_date u32
	offset   i64
	mode     u32
	has_mode bool
	payload  []u8
}

fn zip_pack(entries_arg cx.Node) cx.Node {
	items := zip_arg_entries(entries_arg) or {
		return mk_err(zip_err_entry, 'zip/pack: entries must be a sequence of maps')
	}
	mut packed := []ZipPackedEntry{cap: items.len}
	mut seen := map[string]bool{}
	mut offset := i64(0)
	for i, item in items {
		if !item.is_map_node() {
			return mk_err(zip_err_entry, 'zip/pack: entry ${i + 1} is not a map')
		}
		m := item
		name_node := m.map_get('name') or {
			return mk_err(zip_err_entry, 'zip/pack: entry ${i + 1} has no "name"')
		}
		name := arg_string(name_node) or {
			return mk_err(zip_err_entry, 'zip/pack: entry ${i + 1}: "name" must be a string')
		}
		if !zip_name_ok(name) {
			return mk_err(zip_err_entry,
				'zip/pack: entry ${i + 1}: unsafe name "${name}" (empty, absolute, "..", or backslash)')
		}
		if name in seen {
			return mk_err(zip_err_entry, 'zip/pack: duplicate entry name "${name}"')
		}
		seen[name] = true
		data_node := m.map_get('data') or {
			return mk_err(zip_err_entry, 'zip/pack: entry ${i + 1} ("${name}") has no "data"')
		}
		data := arg_bytes(data_node) or {
			return mk_err(zip_err_entry, 'zip/pack: entry ${i + 1} ("${name}"): "data" must be bytes')
		}
		mut method_name := 'deflate'
		if mn := m.map_get('method') {
			method_name = arg_string(mn) or {
				return mk_err(zip_err_entry, 'zip/pack: entry "${name}": "method" must be a string')
			}
			if method_name !in ['store', 'deflate'] {
				return mk_err(zip_err_entry,
					'zip/pack: entry "${name}": method must be "store" or "deflate", got "${method_name}"')
			}
		}
		mut mtime := zip_dos_epoch_unix
		if tn := m.map_get('mtime-unix') {
			mtime = arg_int(tn) or {
				return mk_err(zip_err_entry, 'zip/pack: entry "${name}": "mtime-unix" must be an int')
			}
		}
		// §2 (RULED: Z-8.2): optional unix permission bits. Absent leaves
		// the emitted bytes byte-identical to the pre-Z-8 archive.
		mut mode := u32(0)
		mut has_mode := false
		if mn := m.map_get('mode') {
			mv := arg_int(mn) or {
				return mk_err(zip_err_entry, 'zip/pack: entry "${name}": "mode" must be an int')
			}
			if mv < 0 || mv > 0xffff {
				return mk_err(zip_err_entry,
					'zip/pack: entry "${name}": "mode" must be unix permission bits in 0..65535, got ${mv}')
			}
			mode = u32(mv)
			has_mode = true
		}
		if i64(data.len) > zip_u32_ceiling {
			return mk_err(zip_err_length,
				'zip/pack: entry "${name}" exceeds the 2^32-1 zip32 size ceiling')
		}
		// §7: deflate only when it wins; empty payloads always store.
		mut method := u32(0)
		mut payload := data.clone()
		if method_name == 'deflate' && data.len > 0 {
			compressed := deflate.compress_raw(data) or {
				return mk_err(zip_err_malformed, 'zip/pack: entry "${name}": deflate failed')
			}
			if compressed.len < data.len {
				method = 8
				payload = compressed.clone()
			}
		}
		dos_time, dos_date := zip_unix_to_dos(mtime)
		if offset > zip_u32_ceiling {
			return mk_err(zip_err_length,
				'zip/pack: entry "${name}" local-header offset exceeds the zip32 ceiling')
		}
		packed << ZipPackedEntry{
			name:     name
			method:   method
			crc:      crc32.sum(data)
			csz:      i64(payload.len)
			usz:      i64(data.len)
			dos_time: dos_time
			dos_date: dos_date
			offset:   offset
			mode:     mode
			has_mode: has_mode
			payload:  payload
		}
		offset += i64(30 + name.len) + i64(payload.len)
	}
	// §6: within the bytes ceiling every size and offset fits zip32; only
	// the entry COUNT can overflow, and that emits an EOCD64 (RULED: Z-8.1)
	// rather than refusing.
	zip64 := packed.len > zip_u16_entry_ceiling
	version_needed := if zip64 { u32(45) } else { u32(20) }
	tail := if zip64 { i64(76) } else { i64(22) }
	mut cd_size := i64(0)
	for p in packed {
		cd_size += i64(46 + p.name.len)
	}
	total := offset + cd_size + tail
	if total > zip_u32_ceiling || offset > zip_u32_ceiling {
		return mk_err(zip_err_length, 'zip/pack: archive would exceed the 2^32-1 ceiling')
	}
	mut out := []u8{cap: int(total)}
	for p in packed {
		zip_put_u32(mut out, zip_sig_lfh)
		zip_put_u16(mut out, version_needed)
		zip_put_u16(mut out, 0x0800)        // flags: UTF-8 names only
		zip_put_u16(mut out, p.method)
		zip_put_u16(mut out, p.dos_time)
		zip_put_u16(mut out, p.dos_date)
		zip_put_u32(mut out, p.crc)
		zip_put_u32(mut out, u32(p.csz))
		zip_put_u32(mut out, u32(p.usz))
		zip_put_u16(mut out, u32(p.name.len))
		zip_put_u16(mut out, 0)             // extra length
		out << p.name.bytes()
		out << p.payload
	}
	for p in packed {
		made_by := if p.has_mode { zip_made_by_unix } else { u32(20) }
		ext_attrs := if p.has_mode { p.mode << 16 } else { u32(0) }
		zip_put_u32(mut out, zip_sig_cdh)
		zip_put_u16(mut out, made_by)       // version made by
		zip_put_u16(mut out, version_needed)
		zip_put_u16(mut out, 0x0800)        // flags: UTF-8 names only
		zip_put_u16(mut out, p.method)
		zip_put_u16(mut out, p.dos_time)
		zip_put_u16(mut out, p.dos_date)
		zip_put_u32(mut out, p.crc)
		zip_put_u32(mut out, u32(p.csz))
		zip_put_u32(mut out, u32(p.usz))
		zip_put_u16(mut out, u32(p.name.len))
		zip_put_u16(mut out, 0)             // extra length
		zip_put_u16(mut out, 0)             // comment length
		zip_put_u16(mut out, 0)             // disk number start
		zip_put_u16(mut out, 0)             // internal attributes
		zip_put_u32(mut out, ext_attrs)     // external attributes
		zip_put_u32(mut out, u32(p.offset))
		out << p.name.bytes()
	}
	if zip64 {
		// §6 (RULED: Z-8.1): EOCD64 record + locator ahead of the zip32
		// EOCD, whose count fields carry the 0xFFFF sentinel.
		z64_off := offset + cd_size
		zip_put_u32(mut out, zip_sig_z64_eocd)
		zip_put_u64(mut out, u64(44))       // size of the remainder of this record
		zip_put_u16(mut out, 45)            // version made by
		zip_put_u16(mut out, 45)            // version needed
		zip_put_u32(mut out, 0)             // this disk
		zip_put_u32(mut out, 0)             // CD start disk
		zip_put_u64(mut out, u64(packed.len))
		zip_put_u64(mut out, u64(packed.len))
		zip_put_u64(mut out, u64(cd_size))
		zip_put_u64(mut out, u64(offset))
		zip_put_u32(mut out, zip_sig_z64_locator)
		zip_put_u32(mut out, 0)             // disk holding the EOCD64
		zip_put_u64(mut out, u64(z64_off))
		zip_put_u32(mut out, 1)             // total disks
	}
	count_field := if zip64 { u32(0xffff) } else { u32(packed.len) }
	zip_put_u32(mut out, zip_sig_eocd)
	zip_put_u16(mut out, 0)                 // this disk
	zip_put_u16(mut out, 0)                 // CD start disk
	zip_put_u16(mut out, count_field)       // entries on this disk
	zip_put_u16(mut out, count_field)       // entries total
	zip_put_u32(mut out, u32(cd_size))
	zip_put_u32(mut out, u32(offset))       // CD offset
	zip_put_u16(mut out, 0)                 // comment length
	return bytes_node(out)
}

// ── read side (§3, §5) ──────────────────────────────────────────────────────

struct ZipDirEntry {
	name       string
	comment    string
	method     u32
	flags      u32
	made_by    u32
	ext_attrs  u32
	crc        u32
	csz        i64
	usz        i64
	dos_time   u32
	dos_date   u32
	lfh_offset i64
}

// zip_entry_mode reports an entry's unix permission bits when the entry
// carries them: a unix version-made-by with a nonzero permission field
// (§2, RULED: Z-8.2). Absent otherwise — never a phantom zero.
fn zip_entry_mode(e ZipDirEntry) ?i64 {
	if (e.made_by >> 8) != 3 {
		return none
	}
	m := (e.ext_attrs >> 16) & 0xffff
	if m == 0 {
		return none
	}
	return i64(m)
}

// zip_locate_eocd scans backward for the end-of-central-directory record
// within the maximal comment span; the record must account for the exact
// remaining tail (its comment length agrees with the bytes that follow).
fn zip_locate_eocd(b []u8) !int {
	if b.len < 22 {
		return error('${zip_err_malformed}|zip: input shorter than an end-of-central-directory record')
	}
	scan_floor := if b.len > zip_eocd_scan_window { b.len - zip_eocd_scan_window } else { 0 }
	for pos := b.len - 22; pos >= scan_floor; pos-- {
		if zip_u32_at(b, pos) == zip_sig_eocd {
			comment_len := int(zip_u16_at(b, pos + 20))
			if pos + 22 + comment_len == b.len {
				return pos
			}
		}
	}
	return error('${zip_err_malformed}|zip: no end-of-central-directory record found')
}

// zip_zip64_extra resolves 0xFFFFFFFF / 0xFFFF sentinels in one
// central-directory record from its 0x0001 zip64 extended-information
// extra field (§5, RULED: Z-8.1). Fields appear in APPNOTE order —
// uncompressed size, compressed size, local-header offset, disk-start
// number — and ONLY for the sentinel-valued ones. A sentinel with no
// covering structure is malformed, not "unsupported".
fn zip_zip64_extra(b []u8, extra_off int, extra_len int, usz_in i64, csz_in i64, off_in i64,
	disk_in i64) !(i64, i64, i64, i64) {
	mut usz := usz_in
	mut csz := csz_in
	mut off := off_in
	mut disk := disk_in
	extra_end := extra_off + extra_len
	if extra_end > b.len {
		return error('${zip_err_malformed}|zip: central-directory extra field overruns the buffer')
	}
	mut q := extra_off
	for q + 4 <= extra_end {
		fid := zip_u16_at(b, q)
		fsz := int(zip_u16_at(b, q + 2))
		if q + 4 + fsz > extra_end {
			return error('${zip_err_malformed}|zip: extra field overruns its record')
		}
		if fid == 0x0001 {
			end := q + 4 + fsz
			mut r := q + 4
			if usz == zip_u32_ceiling {
				if r + 8 > end {
					return error('${zip_err_malformed}|zip: zip64 extra field is too short for the uncompressed size')
				}
				usz = zip_i64_bounded(zip_u64_at(b, r))!
				r += 8
			}
			if csz == zip_u32_ceiling {
				if r + 8 > end {
					return error('${zip_err_malformed}|zip: zip64 extra field is too short for the compressed size')
				}
				csz = zip_i64_bounded(zip_u64_at(b, r))!
				r += 8
			}
			if off == zip_u32_ceiling {
				if r + 8 > end {
					return error('${zip_err_malformed}|zip: zip64 extra field is too short for the local-header offset')
				}
				off = zip_i64_bounded(zip_u64_at(b, r))!
				r += 8
			}
			if disk == 0xffff {
				if r + 4 > end {
					return error('${zip_err_malformed}|zip: zip64 extra field is too short for the disk-start number')
				}
				disk = i64(zip_u32_at(b, r))
			}
			return usz, csz, off, disk
		}
		q += 4 + fsz
	}
	return error('${zip_err_malformed}|zip: zip64 sentinel with no 0x0001 extra field')
}

// zip_read_directory locates the EOCD, resolves the zip64 structures when
// present, applies the §5 archive-level refusals, and walks the central
// directory. Refusals ride the "CODE|message" error convention below.
fn zip_read_directory(b []u8) ![]ZipDirEntry {
	eocd := zip_locate_eocd(b)!
	if zip_u16_at(b, eocd + 4) != 0 || zip_u16_at(b, eocd + 6) != 0 {
		return error('${zip_err_unsupported}|zip: multi-disk archives are not supported')
	}
	n_disk := i64(zip_u16_at(b, eocd + 8))
	mut n_total := i64(zip_u16_at(b, eocd + 10))
	mut cd_size := i64(zip_u32_at(b, eocd + 12))
	mut cd_offset := i64(zip_u32_at(b, eocd + 16))
	// §5 (RULED: Z-8.1): the zip64 locator sits immediately before the
	// zip32 EOCD and points at the EOCD64 record, whose fields win.
	if eocd >= 20 && zip_u32_at(b, eocd - 20) == zip_sig_z64_locator {
		loc := eocd - 20
		if zip_u32_at(b, loc + 4) != 0 || zip_u32_at(b, loc + 16) > 1 {
			return error('${zip_err_unsupported}|zip: multi-disk archives are not supported')
		}
		z64_u := zip_u64_at(b, loc + 8)
		if z64_u > u64(loc) {
			return error('${zip_err_malformed}|zip: zip64 locator points outside the archive')
		}
		p := int(z64_u)
		if p + 56 > loc || zip_u32_at(b, p) != zip_sig_z64_eocd {
			return error('${zip_err_malformed}|zip: zip64 locator does not point at an EOCD64 record')
		}
		if zip_u32_at(b, p + 16) != 0 || zip_u32_at(b, p + 20) != 0 {
			return error('${zip_err_unsupported}|zip: multi-disk archives are not supported')
		}
		n_disk64 := zip_u64_at(b, p + 24)
		n_total64 := zip_u64_at(b, p + 32)
		cd_size64 := zip_u64_at(b, p + 40)
		cd_offset64 := zip_u64_at(b, p + 48)
		if n_total64 > u64(b.len) || cd_size64 > u64(b.len) || cd_offset64 > u64(b.len) {
			return error('${zip_err_malformed}|zip: zip64 geometry exceeds the archive')
		}
		if n_disk64 != n_total64 {
			return error('${zip_err_malformed}|zip: entry-count fields disagree')
		}
		n_total = i64(n_total64)
		cd_size = i64(cd_size64)
		cd_offset = i64(cd_offset64)
	} else {
		// A size/offset sentinel with no covering zip64 structure is
		// structural (§5). The COUNT field is deliberately not treated as
		// a sentinel here: an archive of exactly 65535 entries writes
		// 0xFFFF legitimately, and a real zip64 count is covered above.
		if cd_size == zip_u32_ceiling || cd_offset == zip_u32_ceiling {
			return error('${zip_err_malformed}|zip: zip64 sentinel with no end-of-central-directory-64 record')
		}
		if n_disk != n_total {
			return error('${zip_err_malformed}|zip: entry-count fields disagree')
		}
	}
	if cd_offset + cd_size > i64(eocd) {
		return error('${zip_err_malformed}|zip: central directory overruns its record')
	}
	// A declared entry count the central directory cannot physically hold is
	// structural — and checking it BEFORE the preallocation below is what
	// stops a hostile 22-byte archive from claiming 65535 entries (or a
	// zip64 one from claiming millions) and charging us the allocation for
	// them. Every central-directory record is at least its 46-byte header.
	if n_total > cd_size / 46 {
		return error('${zip_err_malformed}|zip: entry count ${n_total} cannot fit a ${cd_size}-byte central directory')
	}
	mut entries := []ZipDirEntry{cap: int(n_total)}
	mut pos := cd_offset
	for _ in 0 .. int(n_total) {
		if pos + 46 > i64(b.len) || zip_u32_at(b, int(pos)) != zip_sig_cdh {
			return error('${zip_err_malformed}|zip: bad central-directory header')
		}
		p := int(pos)
		made_by := zip_u16_at(b, p + 4)
		flags := zip_u16_at(b, p + 8)
		method := zip_u16_at(b, p + 10)
		dos_time := zip_u16_at(b, p + 12)
		dos_date := zip_u16_at(b, p + 14)
		crc := zip_u32_at(b, p + 16)
		name_len := int(zip_u16_at(b, p + 28))
		extra_len := int(zip_u16_at(b, p + 30))
		comment_len := int(zip_u16_at(b, p + 32))
		ext_attrs := zip_u32_at(b, p + 38)
		if pos + i64(46 + name_len + extra_len + comment_len) > i64(b.len) {
			return error('${zip_err_malformed}|zip: central-directory record overruns the buffer')
		}
		mut csz := i64(zip_u32_at(b, p + 20))
		mut usz := i64(zip_u32_at(b, p + 24))
		mut lfh_offset := i64(zip_u32_at(b, p + 42))
		mut disk_no := i64(zip_u16_at(b, p + 34))
		if usz == zip_u32_ceiling || csz == zip_u32_ceiling
			|| lfh_offset == zip_u32_ceiling || disk_no == 0xffff {
			usz, csz, lfh_offset, disk_no = zip_zip64_extra(b, p + 46 + name_len, extra_len,
				usz, csz, lfh_offset, disk_no)!
		}
		if disk_no != 0 {
			return error('${zip_err_unsupported}|zip: multi-disk archives are not supported')
		}
		name_bytes := b[p + 46..p + 46 + name_len]
		name := name_bytes.bytestr()
		if !utf8_validate(name_bytes) {
			return error('${zip_err_malformed}|zip: entry name is not valid UTF-8')
		}
		// §2 (RULED: Z-8.3): comments are advisory metadata — a non-UTF-8
		// comment decodes lossily rather than refusing the archive.
		comment_off := p + 46 + name_len + extra_len
		comment := if comment_len > 0 {
			utf8_lossy(b[comment_off..comment_off + comment_len])
		} else {
			''
		}
		entries << ZipDirEntry{
			name:       name
			comment:    comment
			method:     method
			flags:      flags
			made_by:    made_by
			ext_attrs:  ext_attrs
			crc:        crc
			csz:        csz
			usz:        usz
			dos_time:   dos_time
			dos_date:   dos_date
			lfh_offset: lfh_offset
		}
		pos += i64(46 + name_len + extra_len + comment_len)
	}
	return entries
}

// zip_decode_entry decodes one directory entry's payload: locates the
// local header, applies the §5 entry-level refusals, inflates when
// deflated, and verifies the stored CRC-32.
fn zip_decode_entry(b []u8, e ZipDirEntry) ![]u8 {
	if e.flags & 1 != 0 {
		return error('${zip_err_unsupported}|zip: entry "${e.name}" is encrypted')
	}
	if e.method != 0 && e.method != 8 {
		return error('${zip_err_unsupported}|zip: entry "${e.name}" uses unsupported compression method ${e.method}')
	}
	// §5 (RULED: Z-8.1): a zip64 entry can describe more bytes than a
	// `bytes` scalar can hold. It LISTS fine; it cannot be materialized.
	if e.usz > zip_u32_ceiling {
		return error('${zip_err_length}|zip: entry "${e.name}": uncompressed size ${e.usz} exceeds the 2^32-1 bytes-scalar ceiling')
	}
	off := e.lfh_offset
	if off < 0 || e.csz < 0 || off + 30 > i64(b.len) || zip_u32_at(b, int(off)) != zip_sig_lfh {
		return error('${zip_err_malformed}|zip: entry "${e.name}": bad local header')
	}
	p := int(off)
	lfh_flags := zip_u16_at(b, p + 6)
	if lfh_flags & 1 != 0 {
		return error('${zip_err_unsupported}|zip: entry "${e.name}" is encrypted')
	}
	name_len := int(zip_u16_at(b, p + 26))
	extra_len := int(zip_u16_at(b, p + 28))
	data_start := off + 30 + i64(name_len) + i64(extra_len)
	if data_start + e.csz > i64(b.len) {
		return error('${zip_err_malformed}|zip: entry "${e.name}": payload overruns the buffer')
	}
	payload := b[int(data_start)..int(data_start + e.csz)]
	mut out := []u8{}
	if e.method == 0 {
		if e.csz != e.usz {
			return error('${zip_err_malformed}|zip: entry "${e.name}": stored sizes disagree')
		}
		out = payload.clone()
	} else {
		res := deflate.decompress_raw_with_consumed(payload) or {
			return error('${zip_err_malformed}|zip: entry "${e.name}": deflate stream is malformed')
		}
		if res.consumed != payload.len {
			return error('${zip_err_malformed}|zip: entry "${e.name}": trailing garbage after the deflate stream')
		}
		out = res.decoded.clone()
		if i64(out.len) != e.usz {
			return error('${zip_err_malformed}|zip: entry "${e.name}": inflated size disagrees with the directory')
		}
	}
	if crc32.sum(out) != e.crc {
		return error('${zip_err_crc}|zip: entry "${e.name}": CRC-32 mismatch')
	}
	return out
}

// zip_err_node converts the read-side error convention ("CODE|message")
// into the catchable err-value the evaluator carries.
fn zip_err_node(e IError) cx.Node {
	msg := e.msg()
	if idx := msg.index('|') {
		return mk_err(msg[..idx], msg[idx + 1..])
	}
	return mk_err(zip_err_malformed, msg)
}

fn zip_unpack(b []u8) cx.Node {
	dir := zip_read_directory(b) or { return zip_err_node(err) }
	mut items := []cx.Node{cap: dir.len}
	for e in dir {
		data := zip_decode_entry(b, e) or { return zip_err_node(err) }
		mut keys := ['name', 'data', 'mtime-unix']
		mut vals := [
			bytes_string_node(e.name),
			bytes_node(data),
			bytes_int_node(zip_dos_to_unix(e.dos_time, e.dos_date)),
		]
		if md := zip_entry_mode(e) {
			keys << 'mode'
			vals << bytes_int_node(md)
		}
		items << zip_map(keys, vals)
	}
	return zip_seq(items)
}

fn zip_entries(b []u8) cx.Node {
	dir := zip_read_directory(b) or { return zip_err_node(err) }
	mut items := []cx.Node{cap: dir.len}
	for e in dir {
		// §5: the listing does not decode, so an unsupported *method* is
		// reported (as its decimal id) rather than refused here.
		method := match e.method {
			0 { 'store' }
			8 { 'deflate' }
			else { e.method.str() }
		}
		mut keys := ['name', 'size', 'compressed-size', 'method', 'crc32', 'comment']
		mut vals := [
			bytes_string_node(e.name),
			bytes_int_node(e.usz),
			bytes_int_node(e.csz),
			bytes_string_node(method),
			bytes_int_node(i64(e.crc)),
			bytes_string_node(e.comment),
		]
		if md := zip_entry_mode(e) {
			keys << 'mode'
			vals << bytes_int_node(md)
		}
		items << zip_map(keys, vals)
	}
	return zip_seq(items)
}

fn zip_extract(b []u8, name string) cx.Node {
	dir := zip_read_directory(b) or { return zip_err_node(err) }
	for e in dir {
		if e.name == name {
			// First central-directory match wins (§3) on hostile repeats.
			data := zip_decode_entry(b, e) or { return zip_err_node(err) }
			return bytes_node(data)
		}
	}
	return mk_err(zip_err_not_found, 'zip/extract: no entry named "${name}"')
}

// zip_comment reads the archive-level (end-of-central-directory) comment
// (§3, RULED: Z-8.3): '' when none, lossily decoded when the bytes are not
// valid UTF-8. Only the archive-level refusals of §5 apply — a comment is
// readable from an archive whose directory this codec would not decode.
fn zip_comment(b []u8) cx.Node {
	eocd := zip_locate_eocd(b) or { return zip_err_node(err) }
	if zip_u16_at(b, eocd + 4) != 0 || zip_u16_at(b, eocd + 6) != 0 {
		return mk_err(zip_err_unsupported, 'zip: multi-disk archives are not supported')
	}
	comment_len := int(zip_u16_at(b, eocd + 20))
	if comment_len == 0 {
		return bytes_string_node('')
	}
	return bytes_string_node(utf8_lossy(b[eocd + 22..eocd + 22 + comment_len]))
}
