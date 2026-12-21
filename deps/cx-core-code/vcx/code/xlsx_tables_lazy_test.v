module code

import hash.crc32
import sync.stdatomic

// xlsx_tables_lazy_test.v — the xlsx module's fixed tables (the slicing-by-8
// CRC-32 tables and the fixed DEFLATE code tables) are built at their first
// use, not at start-up (cx-private#1934, the start-up time): as module
// constants every cx process built them before main, ~1.06 M instructions
// (the distance-code map alone walked all 32,768 distances), whether or not
// the program reads or writes a workbook. The tables are process-wide, so
// this file holds this one test: it runs in a fresh process.

fn test_a_process_builds_the_xlsx_tables_at_their_first_use_once() {
	before := stdatomic.load_u64(&g_xlsx_fixed_built)
	assert before == 0, 'the xlsx tables were built ${before} times before any xlsx use (start-up)'
	data := 'cx start-up'.bytes()
	assert xlsx_crc_update(0, data) == crc32.sum(data)
	assert stdatomic.load_u64(&g_xlsx_fixed_built) == 1
	// a deflate round trip reads every table; nothing builds them again
	text := 'abcabcabcabc <row r="1"><c r="A1"/></row>'.repeat(64).bytes()
	mut sink := &XlsxBufferSink{}
	mut d := xlsx_deflater_new(sink)
	d.write(text) or { panic(err) }
	d.finish() or { panic(err) }
	mut inf := xlsx_inflater_new(xlsx_slice_source(sink.data))
	mut buf := []u8{len: 4096}
	mut back := []u8{}
	for {
		n := inf.read(mut buf) or { panic(err) }
		if n == 0 {
			break
		}
		back << buf[..n]
	}
	assert back == text, 'the deflate round trip changed the bytes'
	assert xlsx_crc_update(0, text) == crc32.sum(text)
	assert stdatomic.load_u64(&g_xlsx_fixed_built) == 1, 'the xlsx tables were built again'
}
