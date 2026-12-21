module arrow

import cx
import os

// Phase C file I/O round-trips (Parquet + Arrow IPC). Active only under
// `-d cx_arrow_files`; a no-op otherwise (the file-I/O wrappers don't exist
// without the flag, and the comptime branch excludes their references).

const sample_table = '[points [table[name::string score::int ratio::float passed::bool]]
  alice 91 0.91 true
  bob 88 0.88 false
  carol 73 0.73 true
]'

fn sample_data_bin() []u8 {
	doc := cx.parse(sample_table) or { panic('parse failed: ${err}') }
	return cx.emit_data_bin_chunked(doc, cx.ChunkedEmitOptions{ chunk_size: 2, compress: .never }) or {
		panic('emit_data_bin_chunked failed: ${err}')
	}
}

fn assert_round_trip(back []u8) {
	doc := cx.parse_data_bin(back) or { panic('parse_data_bin failed: ${err}') }
	txt := cx.emit_cx(doc)
	// a float renders in its canonical form (canonical.md §2.5): 0.91 is 9.1e-1
	for needle in ['alice', 'bob', 'carol', '91', '88', '73', '9.1e-1', '8.8e-1', '7.3e-1'] {
		assert txt.contains(needle), 'round-trip missing ${needle}: ${txt}'
	}
	// every row whole, its bool included (cx-core-data#88: the bool column read back false on
	// every row)
	for row in ['alice 91 9.1e-1 true', 'bob 88 8.8e-1 false', 'carol 73 7.3e-1 true'] {
		assert txt.contains(row), 'round-trip missing the row `${row}`: ${txt}'
	}
}

fn test_parquet_round_trip() {
	$if cx_arrow_files ? {
		framed := sample_data_bin()
		path := os.join_path(os.temp_dir(), 'cx_arrow_files_parquet.parquet')
		write_parquet_data_bin(framed, path) or { panic('write_parquet: ${err}') }
		assert os.exists(path), 'parquet file not written'
		back := read_parquet_to_data_bin(path) or { panic('read_parquet: ${err}') }
		os.rm(path) or {}
		assert_round_trip(back)
	}
}

fn test_ipc_round_trip() {
	$if cx_arrow_files ? {
		framed := sample_data_bin()
		path := os.join_path(os.temp_dir(), 'cx_arrow_files_ipc.arrow')
		write_ipc_data_bin(framed, path) or { panic('write_ipc: ${err}') }
		assert os.exists(path), 'ipc file not written'
		back := read_ipc_to_data_bin(path) or { panic('read_ipc: ${err}') }
		os.rm(path) or {}
		assert_round_trip(back)
	}
}
