module main

import os

// build_ship_shim_test.v — an executable a columnar cx builds carries the Arrow file shim beside it
// (cx-platform-reference#15, piece 3 of the sized native gap). cx-columnar is built with
// -d cx_arrow_lazy: OUT links nothing of Arrow and loads libcx_arrow_shim on its first Parquet or
// Arrow IPC file, from $CX_ARROW_SHIM, else beside OUT, else OUT's target/ or ../lib. A `cx-columnar
// build [--native] PROG -o /elsewhere/OUT` wrote OUT alone, so OUT's first Parquet put failed with
// "cannot load the Arrow file shim" unless CX_ARROW_SHIM named the build box's copy. cx build now
// finds the shim the building cx loads (the same order) and writes it beside OUT.

fn shim_tmp(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx-ship-shim-${tag}-${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn test_the_shim_name_is_the_platform_library_name() {
	n := build_arrow_shim_name()
	assert n.starts_with('libcx_arrow_shim.')
	$if macos {
		assert n == 'libcx_arrow_shim.dylib'
	}
	$if linux {
		assert n == 'libcx_arrow_shim.so'
	}
}

fn test_the_building_cx_finds_the_shim_in_the_loader_order() {
	d := shim_tmp('find')
	defer {
		os.rmdir_all(d) or {}
	}
	name := build_arrow_shim_name()
	exe := os.join_path(d, 'bin', 'cx-columnar')
	os.mkdir_all(os.join_path(d, 'bin', 'target')) or { panic(err) }
	os.mkdir_all(os.join_path(d, 'lib')) or { panic(err) }
	// none anywhere: no source
	assert build_arrow_shim_source('', exe) == ''
	// ../lib, then target/, then beside the executable: the nearest wins
	os.write_file(os.join_path(d, 'lib', name), 'lib') or { panic(err) }
	assert build_arrow_shim_source('', exe) == os.join_path(d, 'bin', '..', 'lib', name)
	os.write_file(os.join_path(d, 'bin', 'target', name), 'target') or { panic(err) }
	assert build_arrow_shim_source('', exe) == os.join_path(d, 'bin', 'target', name)
	os.write_file(os.join_path(d, 'bin', name), 'beside') or { panic(err) }
	assert build_arrow_shim_source('', exe) == os.join_path(d, 'bin', name)
	// $CX_ARROW_SHIM names it first; a name that is not there is no source
	other := os.join_path(d, 'elsewhere.dylib')
	os.write_file(other, 'env') or { panic(err) }
	assert build_arrow_shim_source(other, exe) == other
	assert build_arrow_shim_source(os.join_path(d, 'missing.dylib'), exe) == ''
}

fn test_the_shim_is_written_beside_out() {
	d := shim_tmp('place')
	defer {
		os.rmdir_all(d) or {}
	}
	name := build_arrow_shim_name()
	src := os.join_path(d, 'box', name)
	os.mkdir_all(os.join_path(d, 'box')) or { panic(err) }
	os.write_file(src, 'the shim bytes') or { panic(err) }
	os.mkdir_all(os.join_path(d, 'install')) or { panic(err) }
	out := os.join_path(d, 'install', 'load')
	os.write_file(out, 'OUT') or { panic(err) }
	dst := build_place_arrow_shim(src, out) or { panic(err) }
	assert dst == os.join_path(os.dir(os.real_path(out)), name)
	assert os.read_file(dst) or { '' } == 'the shim bytes'
	// a stale shim beside OUT is replaced by the building cx's own
	os.write_file(dst, 'stale') or { panic(err) }
	assert build_place_arrow_shim(src, out) or { panic(err) } == dst
	assert os.read_file(dst) or { '' } == 'the shim bytes'
	// OUT written beside the shim it would load (cx-columnar's own directory): nothing to copy
	out2 := os.join_path(d, 'box', 'load')
	os.write_file(out2, 'OUT') or { panic(err) }
	assert build_place_arrow_shim(src, out2) or { panic(err) } == ''
	// no shim found: nothing written
	assert build_place_arrow_shim('', out) or { panic(err) } == ''
}
