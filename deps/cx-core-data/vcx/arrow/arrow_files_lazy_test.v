module arrow

import cx
import os

// cx-private#2022: under `-d cx_arrow_lazy` the module links no Arrow — the C++ shim
// (libcx_arrow_shim, linked to libarrow and libparquet) is loaded on the first file
// operation, so a program that never reads or writes a Parquet or Arrow IPC file never
// loads Arrow: the shim is not loaded before the first write, is after it, and the round
// trip is the one the linked build answers. Its own file, so its own process: in
// arrow_files_test.v the round trips before it would have loaded the shim already.
// Active only under `-d cx_arrow_files -d cx_arrow_lazy`; a no-op otherwise.

const lazy_sample_table = '[points [table[name::string score::int]]
  alice 91
  bob 88
]'

fn test_a_lazy_build_loads_the_shim_on_its_first_file() {
	$if cx_arrow_files ? {
		$if cx_arrow_lazy ? {
			assert !arrow_shim_loaded(), 'the shim was loaded before any file operation'
			doc := cx.parse(lazy_sample_table) or { panic('parse failed: ${err}') }
			framed := cx.emit_data_bin_chunked(doc, cx.ChunkedEmitOptions{
				chunk_size: 2
				compress:   .never
			}) or { panic('emit_data_bin_chunked failed: ${err}') }
			path := os.join_path(os.temp_dir(), 'cx_arrow_files_lazy.parquet')
			write_parquet_data_bin(framed, path) or { panic('write_parquet: ${err}') }
			assert arrow_shim_loaded(), 'the first file operation did not load the shim'
			back := read_parquet_to_data_bin(path) or { panic('read_parquet: ${err}') }
			os.rm(path) or {}
			txt := cx.emit_cx(cx.parse_data_bin(back) or { panic('parse_data_bin failed: ${err}') })
			for needle in ['alice', 'bob', '91', '88'] {
				assert txt.contains(needle), 'round-trip missing ${needle}: ${txt}'
			}
		}
	}
}
