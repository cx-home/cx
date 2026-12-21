module main

import os
import strings

// gen_case_tables — generates vcx/code/unicode_case_tables.v, the case tables
// of cx-stdlib/strings, from the Unicode Character Database this repository
// pins (cx-private#1872's sibling cx-private#1871 §1: the module read V's
// rune tables, which are Go's and Unicode 15; cx's NFC tables are UCD 16.0.0,
// so casing and normalization now sit on one version).
//
// Inputs (tools/ucd/16.0.0/, byte for byte unicode.org Public/16.0.0/ucd/,
// via unicode-org/unicodetools 48d732faae1b; Unicode License v3, LICENSE):
//   UnicodeData.txt   simple upper / lower / title mappings (fields 12–14),
//                     the general category (field 2)
//   SpecialCasing.txt the unconditional full mappings (conditional lines —
//                     Final_Sigma, the locale lines — are rules in code)
//   CaseFolding.txt   default full case folding: status C + F
//
// Run from the repository root:
//   v run tools/gen_case_tables.v
//
// Regenerating against a newer UCD is a visible change to every case verb:
// strings.md §3.3 names the version.

const ucd_version = '16.0.0'
const ucd_dir = 'tools/ucd/${ucd_version}'
const out_path = 'vcx/code/unicode_case_tables.v'

struct Pair {
	cp u32
	to u32
}

struct Multi {
	cp u32
	to []u32
}

fn hex(s string) u32 {
	return u32(s.trim_space().parse_uint(16, 32) or { panic('bad code point `${s}`') })
}

fn cps(s string) []u32 {
	mut out := []u32{}
	for t in s.trim_space().split(' ') {
		if t.len > 0 {
			out << hex(t)
		}
	}
	return out
}

// ranges collapses a sorted code-point list into [start, end] pairs.
fn ranges(list []u32) []u32 {
	mut out := []u32{}
	mut i := 0
	for i < list.len {
		start := list[i]
		mut end := start
		for i + 1 < list.len && list[i + 1] == end + 1 {
			i++
			end = list[i]
		}
		out << start
		out << end
		i++
	}
	return out
}

fn emit_pairs(mut b strings.Builder, name string, list []Pair) {
	b.writeln('const ${name}_keys = [')
	for i, p in list {
		if i % 8 == 0 {
			b.write_string('\t')
		}
		b.write_string('u32(0x${p.cp.hex()}), ')
		if i % 8 == 7 {
			b.writeln('')
		}
	}
	b.writeln('\n]')
	b.writeln('const ${name}_vals = [')
	for i, p in list {
		if i % 8 == 0 {
			b.write_string('\t')
		}
		b.write_string('u32(0x${p.to.hex()}), ')
		if i % 8 == 7 {
			b.writeln('')
		}
	}
	b.writeln('\n]')
	b.writeln('')
}

fn emit_multi(mut b strings.Builder, name string, list []Multi) {
	// keys; offsets into one flat code-point array (entry i is
	// cps[off[i]..off[i + 1]])
	b.writeln('const ${name}_keys = [')
	for i, m in list {
		if i % 8 == 0 {
			b.write_string('\t')
		}
		b.write_string('u32(0x${m.cp.hex()}), ')
		if i % 8 == 7 {
			b.writeln('')
		}
	}
	b.writeln('\n]')
	b.writeln('const ${name}_off = [')
	mut off := 0
	for i, m in list {
		if i % 12 == 0 {
			b.write_string('\t')
		}
		b.write_string('u16(${off}), ')
		off += m.to.len
		if i % 12 == 11 {
			b.writeln('')
		}
	}
	b.writeln('u16(${off}),\n]')
	b.writeln('const ${name}_cps = [')
	mut n := 0
	for m in list {
		for c in m.to {
			if n % 8 == 0 {
				b.write_string('\t')
			}
			b.write_string('u32(0x${c.hex()}), ')
			if n % 8 == 7 {
				b.writeln('')
			}
			n++
		}
	}
	b.writeln('\n]')
	b.writeln('')
}

fn emit_ranges(mut b strings.Builder, name string, rs []u32) {
	b.writeln('const ${name} = [')
	for i := 0; i < rs.len; i += 2 {
		if (i / 2) % 4 == 0 {
			b.write_string('\t')
		}
		b.write_string('u32(0x${rs[i].hex()}), u32(0x${rs[i + 1].hex()}), ')
		if (i / 2) % 4 == 3 {
			b.writeln('')
		}
	}
	b.writeln('\n]')
	b.writeln('')
}

fn main() {
	ud := os.read_file('${ucd_dir}/UnicodeData.txt') or { panic('missing ${ucd_dir}/UnicodeData.txt') }
	sc := os.read_file('${ucd_dir}/SpecialCasing.txt') or { panic('missing SpecialCasing.txt') }
	cf := os.read_file('${ucd_dir}/CaseFolding.txt') or { panic('missing CaseFolding.txt') }

	mut upper := []Pair{}
	mut lower := []Pair{}
	mut title := []Pair{}
	mut letters := []u32{}
	mut cased := []u32{}
	mut ignorable := []u32{}
	mut range_start := u32(0)
	for line in ud.split_into_lines() {
		if line.len == 0 {
			continue
		}
		f := line.split(';')
		cp := hex(f[0])
		cat := f[2]
		name := f[1]
		// a `<…, First>` / `<…, Last>` pair names a range of one category
		mut span := [cp]
		if name.ends_with(', First>') {
			range_start = cp
			continue
		}
		if name.ends_with(', Last>') {
			span = []u32{}
			for c := range_start; c <= cp; c++ {
				span << c
			}
		}
		for c in span {
			if cat.starts_with('L') {
				letters << c
			}
			if cat in ['Lu', 'Ll', 'Lt'] {
				cased << c
			}
			if cat in ['Mn', 'Me', 'Cf', 'Lm', 'Sk'] {
				ignorable << c
			}
		}
		if f[12].len > 0 {
			upper << Pair{cp, hex(f[12])}
		}
		if f[13].len > 0 {
			lower << Pair{cp, hex(f[13])}
		}
		if f[14].len > 0 {
			title << Pair{cp, hex(f[14])}
		} else if f[12].len > 0 {
			// no titlecase field: the titlecase is the uppercase
			title << Pair{cp, hex(f[12])}
		}
	}
	// Other_Lowercase / Other_Uppercase letters (ª º ʰ, the circled letters)
	// are cased too; they carry a mapping or are Lm/Lo/So with case — the
	// letters that have any simple mapping count as cased.
	for p in upper {
		cased << p.cp
	}
	for p in lower {
		cased << p.cp
	}
	// Word_Break MidLetter / MidNumLet / Single_Quote are case-ignorable
	for c in [u32(0x27), 0x2E, 0x3A, 0xB7, 0x387, 0x55F, 0x5F4, 0x2018, 0x2019, 0x2024, 0x2027,
		0xFE13, 0xFE52, 0xFE55, 0xFF07, 0xFF0E, 0xFF1A] {
		ignorable << c
	}
	cased.sort()
	cased = dedup(cased)
	ignorable.sort()
	ignorable = dedup(ignorable)

	mut full_upper := []Multi{}
	mut full_lower := []Multi{}
	mut full_title := []Multi{}
	for line in sc.split_into_lines() {
		t := line.all_before('#').trim_space()
		if t.len == 0 {
			continue
		}
		f := t.split(';')
		// <code>; <lower>; <title>; <upper>; (<condition_list>;)?
		if f.len > 5 && f[4].trim_space().len > 0 {
			continue // conditional — a rule in code
		}
		cp := hex(f[0])
		lo := cps(f[1])
		ti := cps(f[2])
		up := cps(f[3])
		if lo != [cp] {
			full_lower << Multi{cp, lo}
		}
		if ti != [cp] {
			full_title << Multi{cp, ti}
		}
		if up != [cp] {
			full_upper << Multi{cp, up}
		}
	}
	mut fold := []Multi{}
	for line in cf.split_into_lines() {
		t := line.all_before('#').trim_space()
		if t.len == 0 {
			continue
		}
		f := t.split(';')
		status := f[1].trim_space()
		if status != 'C' && status != 'F' {
			continue
		}
		fold << Multi{hex(f[0]), cps(f[2])}
	}
	upper.sort(a.cp < b.cp)
	lower.sort(a.cp < b.cp)
	title.sort(a.cp < b.cp)
	full_upper.sort(a.cp < b.cp)
	full_lower.sort(a.cp < b.cp)
	full_title.sort(a.cp < b.cp)
	fold.sort(a.cp < b.cp)

	mut b := strings.new_builder(1 << 20)
	b.writeln('module code')
	b.writeln('')
	b.writeln('// GENERATED by tools/gen_case_tables.v from UCD ${ucd_version} — do not edit.')
	b.writeln('// The case tables of cx-stdlib/strings (strings.md §3.3; cx-private#1871).')
	b.writeln('')
	b.writeln("pub const unicode_case_version = '${ucd_version}'")
	b.writeln('')
	emit_pairs(mut b, 'uc_simple_upper', upper)
	emit_pairs(mut b, 'uc_simple_lower', lower)
	emit_pairs(mut b, 'uc_simple_title', title)
	emit_multi(mut b, 'uc_full_upper', full_upper)
	emit_multi(mut b, 'uc_full_lower', full_lower)
	emit_multi(mut b, 'uc_full_title', full_title)
	emit_multi(mut b, 'uc_fold', fold)
	emit_ranges(mut b, 'uc_letter_ranges', ranges(letters))
	emit_ranges(mut b, 'uc_cased_ranges', ranges(cased))
	emit_ranges(mut b, 'uc_ignorable_ranges', ranges(ignorable))
	os.write_file(out_path, b.str()) or { panic(err) }
	println('wrote ${out_path}: upper ${upper.len}, lower ${lower.len}, title ${title.len}, full upper ${full_upper.len}, full lower ${full_lower.len}, full title ${full_title.len}, fold ${fold.len}, letter ranges ${letters.len}')
}

fn dedup(l []u32) []u32 {
	mut out := []u32{}
	for i, c in l {
		if i == 0 || c != l[i - 1] {
			out << c
		}
	}
	return out
}
