module store

import math
import strconv

// store_pgwire_binary.v — the binary format of the types the listener answers
// (cx-platform-store#92, store.md §6.6). The PostgreSQL JDBC driver switches a
// statement it has run prepareThreshold (5) times to a named server statement
// and then asks for binary results — and sends binary parameters — for the
// integer, float and numeric types; DBeaver re-runs its metadata and data-tab
// statements, so it reaches that switch. A cell is encoded from its text form
// by the column's type oid; a type without a binary form here refuses 0A000.

const pg_bin_types = [16, 18, 19, 20, 21, 23, 25, 26, 700, 701, 1043, 1700]

// pg_bin_encode: the binary form of a text cell of type `oid`.
fn pg_bin_encode(oid int, v string) ![]u8 {
	match oid {
		20 {
			n := strconv.parse_int(v, 10, 64) or { return error('int8 `${v}`') }
			return pg_be64(u64(n))
		}
		21 {
			n := strconv.parse_int(v, 10, 16) or { return error('int2 `${v}`') }
			return pg_be16(int(n))
		}
		23, 26 {
			n := strconv.parse_int(v, 10, 64) or { return error('int4 `${v}`') }
			return pg_be32(int(u32(n)))
		}
		16 {
			b := u8(if v in ['t', 'true', '1'] { 1 } else { 0 })
			return [b]
		}
		700 {
			f := strconv.atof64(v) or { return error('float4 `${v}`') }
			return pg_be32(int(math.f32_bits(f32(f))))
		}
		701 {
			f := strconv.atof64(v) or { return error('float8 `${v}`') }
			return pg_be64(math.f64_bits(f))
		}
		1700 {
			return pg_numeric_encode(v)
		}
		18, 19, 25, 1043 {
			return v.bytes()
		}
		else {
			return error('type oid ${oid} has no binary form in this listener')
		}
	}
}

// pg_bin_decode: the text form of a binary parameter of declared type `oid`.
fn pg_bin_decode(oid int, b []u8) !string {
	match oid {
		20 {
			if b.len != 8 {
				return error('int8 parameter of ${b.len} bytes')
			}
			return '${i64(pg_read64(b))}'
		}
		21 {
			if b.len != 2 {
				return error('int2 parameter of ${b.len} bytes')
			}
			return '${i16(u16(b[0]) << 8 | u16(b[1]))}'
		}
		23 {
			if b.len != 4 {
				return error('int4 parameter of ${b.len} bytes')
			}
			return '${pg_read32(b, 0)}'
		}
		26 {
			if b.len != 4 {
				return error('oid parameter of ${b.len} bytes')
			}
			return '${u32(pg_read32(b, 0))}'
		}
		16 {
			return if b.len == 1 && b[0] != 0 { 'true' } else { 'false' }
		}
		700 {
			if b.len != 4 {
				return error('float4 parameter of ${b.len} bytes')
			}
			return '${math.f32_from_bits(u32(pg_read32(b, 0)))}'
		}
		701 {
			if b.len != 8 {
				return error('float8 parameter of ${b.len} bytes')
			}
			return '${math.f64_from_bits(pg_read64(b))}'
		}
		1700 {
			return pg_numeric_decode(b)
		}
		18, 19, 25, 1043, 0 {
			return b.bytestr()
		}
		else {
			return error('a binary parameter of type oid ${oid} is not served — bind it in text format')
		}
	}
}

fn pg_be64(n u64) []u8 {
	return [u8(n >> 56), u8(n >> 48), u8(n >> 40), u8(n >> 32), u8(n >> 24), u8(n >> 16), u8(n >> 8),
		u8(n)]
}

fn pg_read64(b []u8) u64 {
	mut n := u64(0)
	for k in 0 .. 8 {
		n = n << 8 | u64(b[k])
	}
	return n
}

// pg_numeric_encode: PostgreSQL's binary numeric — ndigits, weight, sign,
// dscale, then base-10000 digits.
fn pg_numeric_encode(v0 string) ![]u8 {
	mut v := v0.trim_space()
	if v == 'NaN' {
		mut out := pg_be16(0)
		out << pg_be16(0)
		out << pg_be16(0xC000)
		out << pg_be16(0)
		return out
	}
	neg := v.starts_with('-')
	if neg || v.starts_with('+') {
		v = v[1..]
	}
	if v.contains('e') || v.contains('E') {
		// an exponent: spell it out as a plain decimal first
		f := strconv.atof64(v) or { return error('numeric `${v0}`') }
		v = strconv.f64_to_str_l(f)
	}
	mut ip := v.all_before('.')
	mut fp := if v.contains('.') { v.all_after('.') } else { '' }
	for c in ip + fp {
		if !c.is_digit() {
			return error('numeric `${v0}`')
		}
	}
	dscale := fp.len
	ip = ip.trim_left('0')
	// group the integer part from the right, the fraction from the left
	for ip.len % 4 != 0 {
		ip = '0' + ip
	}
	for fp.len % 4 != 0 {
		fp += '0'
	}
	mut digits := []int{}
	for k := 0; k < ip.len; k += 4 {
		digits << ip[k..k + 4].int()
	}
	mut weight := digits.len - 1
	for k := 0; k < fp.len; k += 4 {
		digits << fp[k..k + 4].int()
	}
	// strip leading and trailing zero groups
	for digits.len > 0 && digits[0] == 0 {
		digits.delete(0)
		weight--
	}
	for digits.len > 0 && digits.last() == 0 {
		digits.delete_last()
	}
	if digits.len == 0 {
		weight = 0
	}
	mut out := pg_be16(digits.len)
	out << pg_be16(weight)
	out << pg_be16(if neg && digits.len > 0 { 0x4000 } else { 0 })
	out << pg_be16(dscale)
	for d in digits {
		out << pg_be16(d)
	}
	return out
}

fn pg_numeric_decode(b []u8) !string {
	if b.len < 8 {
		return error('numeric parameter of ${b.len} bytes')
	}
	nd := int(u16(b[0]) << 8 | u16(b[1]))
	weight := int(i16(u16(b[2]) << 8 | u16(b[3])))
	sign := int(u16(b[4]) << 8 | u16(b[5]))
	dscale := int(u16(b[6]) << 8 | u16(b[7]))
	if sign == 0xC000 {
		return 'NaN'
	}
	if b.len < 8 + 2 * nd {
		return error('numeric parameter truncated')
	}
	mut ip := ''
	mut fp := ''
	for k in 0 .. nd {
		d := int(u16(b[8 + 2 * k]) << 8 | u16(b[9 + 2 * k]))
		g := '${d:04d}'
		if k <= weight {
			ip += g
		} else {
			fp += g
		}
	}
	// groups past the digits on either side are zeros
	for _ in 0 .. weight + 1 - nd {
		ip += '0000'
	}
	if weight < -1 {
		fp = '0000'.repeat(-1 - weight) + fp
	}
	ip = ip.trim_left('0')
	if ip == '' {
		ip = '0'
	}
	for fp.len < dscale {
		fp += '0'
	}
	fp = fp[..dscale]
	s := if dscale > 0 { '${ip}.${fp}' } else { ip }
	return if sign == 0x4000 { '-' + s } else { s }
}

// pg_row_fmt: a DataRow of text cells, each in the format its column was
// asked for (0 text, 1 binary; one code for all columns, or one a column).
fn pg_row_fmt(cells []?string, oids []int, fmts []int) ![]u8 {
	mut dr := pg_be16(cells.len)
	for k, c in cells {
		f := if fmts.len == 1 { fmts[0] } else if k < fmts.len { fmts[k] } else { 0 }
		if v := c {
			b := if f == 1 { pg_bin_encode(oids[k], v)! } else { v.bytes() }
			dr << pg_be32(b.len)
			dr << b
		} else {
			dr << pg_be32(-1)
		}
	}
	return pg_msg(`D`, dr)
}
