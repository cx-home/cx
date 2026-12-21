module arrow

import cx
import os
import strings

// cx-platform-store#26: a Parquet or Arrow IPC file is written through
// file_buffer_bytes of memory. Arrow's file stream handed the operating system
// every piece the writer made — a write call for each page header and each page
// of a Parquet column chunk, for each part of an IPC message — so the 10,000-row
// part of a store's put-docs commit was hundreds of write calls (368 of the part
// writer's 562 samples in a 10,000,000-row load, w26 on box-2). file_writes counts
// the calls: a file takes one for each file_buffer_bytes it holds and one for
// what is left, and reads back as it did.
// Active only under `-d cx_arrow_files`; a no-op otherwise.

const buffered_rows = 20000

fn buffered_data_bin() []u8 {
	mut sb := strings.new_builder(buffered_rows * 48)
	sb.writeln('[orders [table[id::string customer::string qty::int price::float open::bool]]')
	for i in 0 .. buffered_rows {
		sb.writeln('  o${i:07} customer-${i % 977} ${i % 13} ${f64(i) / 8.0} ${i % 2 == 0}')
	}
	sb.writeln(']')
	doc := cx.parse(sb.str()) or { panic('parse failed: ${err}') }
	return cx.emit_data_bin_chunked(doc, cx.ChunkedEmitOptions{ chunk_size: 4096, compress: .never }) or {
		panic('emit_data_bin_chunked failed: ${err}')
	}
}

fn assert_buffered_back(back []u8) {
	txt := cx.emit_cx(cx.parse_data_bin(back) or { panic('parse_data_bin failed: ${err}') })
	for needle in ['o0000000 customer-0 0 ', 'o0019999 customer-459 5 ', 'o0010000 customer-230 3 '] {
		assert txt.contains(needle), 'the file read back without the row `${needle}`'
	}
	assert txt.count('customer-') == buffered_rows, 'the file read back ${txt.count('customer-')} rows of ${buffered_rows}'
}

// writes_bound — the write calls a file of `size` bytes may take: one for each
// whole buffer, one for what is left, and one more for a piece the writer hands
// over larger than the buffer (it goes through by itself).
fn writes_bound(size i64) i64 {
	return size / file_buffer_bytes() + 2
}

fn test_a_parquet_file_is_written_a_buffer_at_a_time() {
	$if cx_arrow_files ? {
		framed := buffered_data_bin()
		path := os.join_path(os.temp_dir(), 'cx_arrow_files_buffered_26_${os.getpid()}.parquet')
		small := os.join_path(os.temp_dir(), 'cx_arrow_files_buffered_26_${os.getpid()}_first.parquet')
		// a lazy build loads the shim on its first file; the count starts there
		write_parquet_data_bin(framed, small) or { panic('write_parquet: ${err}') }
		os.rm(small) or {}
		assert file_buffer_bytes() == 1 << 20, 'a file writer holds ${file_buffer_bytes()} bytes before it writes, not 1 MiB'
		before := file_writes()
		assert before >= 1, 'the first file counted ${before} write calls'
		write_parquet_data_bin(framed, path) or { panic('write_parquet: ${err}') }
		calls := file_writes() - before
		size := i64(os.file_size(path))
		back := read_parquet_to_data_bin(path) or { panic('read_parquet: ${err}') }
		os.rm(path) or {}
		assert size > 100000, 'the Parquet file of ${buffered_rows} rows is ${size} bytes'
		assert calls >= 1 && calls <= writes_bound(size), 'a Parquet file of ${size} bytes took ${calls} write calls, over ${writes_bound(size)} (one a buffer of ${file_buffer_bytes()} bytes)'
		assert_buffered_back(back)
	}
}

fn test_an_ipc_file_is_written_a_buffer_at_a_time() {
	$if cx_arrow_files ? {
		framed := buffered_data_bin()
		path := os.join_path(os.temp_dir(), 'cx_arrow_files_buffered_26_${os.getpid()}.arrow')
		write_ipc_data_bin(framed, path) or { panic('write_ipc: ${err}') }
		os.rm(path) or {}
		before := file_writes()
		write_ipc_data_bin(framed, path) or { panic('write_ipc: ${err}') }
		calls := file_writes() - before
		size := i64(os.file_size(path))
		back := read_ipc_to_data_bin(path) or { panic('read_ipc: ${err}') }
		os.rm(path) or {}
		assert size > 100000, 'the Arrow IPC file of ${buffered_rows} rows is ${size} bytes'
		assert calls >= 1 && calls <= writes_bound(size), 'an Arrow IPC file of ${size} bytes took ${calls} write calls, over ${writes_bound(size)} (one a buffer of ${file_buffer_bytes()} bytes)'
		assert_buffered_back(back)
	}
}
