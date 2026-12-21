module code

import os
import cx

// io_handle_lookup_test.v — cx-private#1923, csv-aggregate at k = 1. Every
// handle verb finds its handle by the `handle` attribute of the `[file …]`
// element: [$io:tell $h] once a row in each worker's take-while, and csv:rows'
// pull once a record — 4,000,000 lookups in all. The id is an int attribute,
// and the lookup read it by writing it out as text and parsing the text back
// (an allocation and a parse per lookup: 4.4 % of csv-aggregate k = 1's
// samples, box-2, cx interpreted, Time Profiler). An int id is read as the int;
// an id held as text (or out of the int range) is read as before, so every
// element answers the id it answered.

fn ioh_file() string {
	p := os.join_path(os.temp_dir(), 'ioh-lookup-${os.getpid()}.txt')
	os.write_file(p, 'alpha\nbeta\n') or { panic(err) }
	return p
}

fn ioh_el(v cx.ScalarValue) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'file'
		attrs: [cx.Attribute{
			name:  'handle'
			value: v
		}]
	})
}

fn test_an_int_handle_id_is_read_without_its_text() {
	caps_set_all()
	effects_trace_disable()
	p := ioh_file()
	defer {
		os.rm(p) or {}
	}
	h := io_open_impl(p, 'r')
	want := io_handle_of(h) or { panic('no handle on ${h}') }
	g_ioh_text_reads = 0
	g_ioh_probe = true
	mut same := 0
	for _ in 0 .. 1000 {
		id := io_handle_of(h) or { -1 }
		if id == want {
			same++
		}
	}
	g_ioh_probe = false
	io_close_id(want)
	assert same == 1000
	assert g_ioh_text_reads == 0, '${g_ioh_text_reads} of 1,000 lookups of an int handle id read it as text'
}

fn test_every_handle_id_reads_as_it_did() {
	assert (io_handle_of(ioh_el(cx.sv_of(i64(7)))) or { -1 }) == 7
	assert (io_handle_of(ioh_el(cx.sv_of(i64(-3)))) or { -1 }) == -3
	assert (io_handle_of(ioh_el(cx.sv_of('12'))) or { -1 }) == 12
	assert (io_handle_of(ioh_el(cx.sv_of('x'))) or { -1 }) == 'x'.int()
	// past the int range: the text's parse answers, never a truncated id
	big := i64(1) << 32 | 3
	assert (io_handle_of(ioh_el(cx.sv_of(big))) or { -1 }) == big.str().int()
	assert (io_handle_of(ioh_el(cx.sv_of(2.0))) or { -1 }) == cx.scalar_value_str_public(cx.sv_of(2.0)).int()
	assert (io_handle_of(cx.mk_string('handle')) or { -1 }) == -1
}

// cx-core-code#242 — csv:rows' read of a 10,000,000-row file peaked above
// Python's csv module. Two of a row's costs were its allocations, not its
// bytes: io_read_line took a fresh 64 KiB read-ahead chunk for every 64 KiB of
// the file (so a line read allocated about the file's size over the walk), and
// a header walk's row was three allocations (the map, its values' array, the
// cells' bytes). A read-only file handle now refills ONE chunk it keeps, and a
// plain line of the header's field count is read into a record whose values
// sit in the map's own block (cx.mk_shaped_map_block): two allocations a row.

fn ioh_lines_file(name string, lines int) string {
	p := os.join_path(os.temp_dir(), '${name}-${os.getpid()}.csv')
	mut sb := []string{cap: lines + 1}
	sb << 'id,customer,total,status,updated_at'
	for i in 1 .. lines + 1 {
		sb << '${i},customer-${i % 1000},${i % 977}.${i % 100},paid,2026-10-${i % 28 + 1}T12:00:00Z'
	}
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn test_a_line_read_refills_one_read_ahead_chunk() {
	caps_set_all()
	effects_trace_disable()
	p := ioh_lines_file('ioh-chunk', 40000) // ~2.2 MB: 34 chunks
	defer {
		os.rm(p) or {}
	}
	size := os.file_size(p)
	h := io_open_impl(p, 'r')
	id := io_handle_of(h) or { panic('no handle on ${h}') }
	mut hh := io_lookup(id) or { panic('no handle ${id}') }
	mut n := 0
	before := gc_total_allocated()
	for {
		_, got := io_read_line(mut hh)
		if !got {
			break
		}
		n++
	}
	allocated := gc_total_allocated() - before
	io_close_id(id)
	assert n == 40001
	// a line inside its chunk is a view of it; only a line across two chunks is
	// copied (a few dozen bytes each), and the chunk is the handle's one buffer
	assert allocated < 2 * u64(io_read_ahead_chunk), 'reading ${size} bytes of lines allocated ${allocated} bytes'
}

fn test_a_csv_rows_record_holds_its_values_in_its_map_block() {
	caps_set_all()
	effects_trace_disable()
	p := ioh_lines_file('ioh-rec', 3)
	defer {
		os.rm(p) or {}
	}
	h := io_open_impl(p, 'r')
	id := io_handle_of(h) or { panic('no handle on ${h}') }
	dialect := cx.mk_element(cx.Element{
		name: 'dialect'
	})
	names := ['id', 'customer', 'total', 'status', 'updated_at']
	hdr := csv_rows_builtin('csv-rows-header', [h, dialect]) or { panic('no header') }
	assert csv_seq_items(hdr) or { []cx.Node{} }.map(csv_node_str(it) or { '' }) == names
	itn := csv_rows_builtin('csv-rows-iter', [h, dialect, hdr]) or { panic('no iter') }
	mut it := itn.iterator_node()
	ms := u64((int(sizeof(cx.ShapedMap)) + 7) & ~7)
	ns := u64(sizeof(cx.Node))
	mut rows := 0
	for {
		row := csv_rows_pull(mut it) or { break }
		rows++
		assert row.map_is_shaped(), 'row ${rows}: ${row}'
		// the record's block (cx-core-data#91: a shaped record is a ShapedMap and
		// its values in one allocation, read through the shaped funnels)
		m := row.shaped_map()
		base := u64(voidptr(m))
		assert u64(voidptr(m.block_vals())) == base + ms, 'row ${rows}: its values are not in its map block'
		// the cells' bytes are their own allocation: a program that keeps one
		// field of every row keeps those bytes, never the whole record
		for j, v in row.map_shaped_vals() {
			at := u64(voidptr(v.string_value().str))
			assert at < base || at >= base + ms + 5 * ns, 'row ${rows}: cell ${j} is inside its map block'
		}
		c := row.map_get('customer') or { panic('no customer') }
		assert c.string_value() == 'customer-${rows}'
	}
	io_close_id(id)
	assert rows == 3
}
