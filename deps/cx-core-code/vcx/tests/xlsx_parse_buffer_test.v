module main

import code
import cx
import encoding.binary
import os
import testenv

// xlsx_parse_buffer_test.v — cx-examples#403 (xlsx.md §2.1): xlsx:parse reads
// a workbook's sheets one after another, and every value a sheet's rows hold
// is a copy of its part's bytes, so the sheets inflate into ONE buffer, not
// one buffer each. Before, each sheet's inflated part (40 MB for the row's
// 200,000-row sheet of five cells) was garbage once its rows were read, and
// five of them moved the collector's goal and a parse's peak (one parse read
// 592 MB against Python's 512).
//
// The workbook is emitted by cx itself: three sheets of buf_rows rows of an
// int, a text naming its sheet and a float, each sheet's part the same size.
// The measure is the bytes the parse allocates in this process
// (gc_total_allocated deltas, the least of three runs, as
// join_case_in_place_test.v measures), so it does not move with load.

const buf_rows = 40_000

fn buf_cx(flags string, prog string) string {
	cxb := testenv.cx_bin()
	res := os.execute('${os.quoted_path(cxb)} ${flags} -e ${os.quoted_path(prog)} 2>&1')
	assert res.exit_code == 0, 'cx -e failed: ${res.output.limit(2000)}'
	return res.output.trim_space()
}

fn buf_sheet(k int) string {
	return "{name: 'S${k}', rows: [?for [in \$i [\$range 1 ${buf_rows}]] [yield [\$i, [\$concat 's${k}-' [% \$i 7]], [* \$i 0.5]]]]}"
}

// buf_book emits a workbook of `sheets` sheets and answers its path.
fn buf_book(name string, sheets int) string {
	path := os.join_path(os.temp_dir(), '${name}_${os.getpid()}.xlsx')
	mut list := []string{}
	for k in 1 .. sheets + 1 {
		list << buf_sheet(k)
	}
	seq := if sheets == 1 { '(${list[0]},)' } else { '(${list.join(', ')})' }
	buf_cx('--allow-read --allow-write', "[?lib 'cx-stdlib/xlsx'] [?lib 'cx-stdlib/io'] [\$io:write-file-bytes '${path}' [\$xlsx:emit {sheets: ${seq}}]]")
	assert os.exists(path), 'the workbook was not written: ${path}'
	return path
}

// buf_part_size answers the largest stated (inflated) size of the zip's
// worksheet parts, read off its central directory.
fn buf_part_size(path string) i64 {
	b := os.read_bytes(path) or { panic(err) }
	mut eocd := -1
	for i := b.len - 22; i >= 0; i-- {
		if binary.little_endian_u32(b[i..i + 4]) == 0x06054b50 {
			eocd = i
			break
		}
	}
	assert eocd >= 0, 'no end of central directory in ${path}'
	n := int(binary.little_endian_u16(b[eocd + 10..eocd + 12]))
	mut at := int(binary.little_endian_u32(b[eocd + 16..eocd + 20]))
	mut best := i64(0)
	for _ in 0 .. n {
		usz := i64(binary.little_endian_u32(b[at + 24..at + 28]))
		nl := int(binary.little_endian_u16(b[at + 28..at + 30]))
		xl := int(binary.little_endian_u16(b[at + 30..at + 32]))
		cl := int(binary.little_endian_u16(b[at + 32..at + 34]))
		name := b[at + 46..at + 46 + nl].bytestr()
		if name.starts_with('xl/worksheets/') && usz > best {
			best = usz
		}
		at += 46 + nl + xl + cl
	}
	return best
}

// buf_allocated answers the bytes `src` allocates, run in this process.
fn buf_allocated(src string) i64 {
	code.caps_set_list(['read']) or { panic('caps_set_list: ${err}') }
	defer {
		code.caps_set_empty()
	}
	mut best := i64(-1)
	for _ in 0 .. 3 {
		gc_collect()
		a0 := gc_total_allocated()
		mut env := code.new_env()
		p := cx.parse_program(src) or { panic('parse failed: ${err}') }
		code.eval(p.body, mut env) or { panic('eval failed: ${err}') }
		gc_collect()
		d := i64(gc_total_allocated()) - i64(a0)
		if best < 0 || d < best {
			best = d
		}
	}
	return best
}

fn buf_parse(path string) string {
	return "[?lib 'cx-stdlib/xlsx'] [?lib 'cx-stdlib/io'] [?let [= \$wb [\$xlsx:parse [\$io:read-file-bytes '${path}']]] [\$count \$wb.sheets]]"
}

fn test_every_sheet_of_a_workbook_reads_as_written() {
	path := buf_book('xlsx_buf_rows', 3)
	defer {
		os.rm(path) or {}
	}
	// each sheet's own rows, its first, a middle and its last, after the
	// later sheets were read into the buffer it was read from
	for k in 1 .. 4 {
		prog := "[?lib 'cx-stdlib/xlsx'] [?lib 'cx-stdlib/io'] [?let [= \$wb [\$xlsx:parse [\$io:read-file-bytes '${path}']]] [= \$r [\$nth \$wb.sheets ${k}].rows] ([\$count \$r], [\$nth \$r 1], [\$nth \$r 20000], [\$nth \$r ${buf_rows}])]"
		got := buf_cx('--allow-read', prog)
		want := "(${buf_rows}, [1, 's${k}-1', 5.0e-1], [20000, 's${k}-1', 1.0e4], [${buf_rows}, 's${k}-2', 2.0e4])"
		assert got == want, 'sheet ${k}: ${got.limit(400)} (want ${want})'
	}
}

fn test_the_sheets_of_a_workbook_inflate_into_one_buffer() {
	one := buf_book('xlsx_buf_one', 1)
	three := buf_book('xlsx_buf_three', 3)
	defer {
		os.rm(one) or {}
		os.rm(three) or {}
	}
	part := buf_part_size(three)
	assert part > 1_000_000, 'a sheet part of ${part} B'
	a1 := buf_allocated(buf_parse(one))
	a3 := buf_allocated(buf_parse(three))
	// each sheet after the first adds its rows, not an inflated part: what a
	// later sheet allocates stays under what the whole one-sheet parse
	// allocates besides its one inflated part
	per := (a3 - a1) / 2
	assert per <= a1 - part, 'each sheet after the first allocated ${per} B against ${a1 - part} B for the one-sheet parse without its ${part} B part (one sheet ${a1} B, three ${a3} B): a buffer per sheet'
}
