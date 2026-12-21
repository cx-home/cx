module cxstore

import os

// https://github.com/cx-home/cx-platform-store/issues/223: a pack past 2 GiB
// (and past 4 GiB) opens and reads back every object equal; a fold that takes
// such a pack as a source writes a merged pack that reads back equal.
// The pack is SPARSE: the header, a hole, then the entries at a base offset
// near 2^31 (or 2^32), then the footer with the shifted u64 offsets — a few
// hundred KB on disk, the sizes of a 2.25 GB / 4.3 GB pack.
// Red (store main fc06a08e): open answers 'cxstore: pack too small'
// (pack_fd_parse refuses size > max_int, the mapped fallback wraps int(size)).
// Green: every object reads back equal, by descriptor and with
// CX_2037_PACKFD=0 alike; the mapped reader refuses typed, never wraps.

const p223_n = 64

fn p223_dir(name string) string {
	d := os.join_path(os.temp_dir(), 'cxstore_p223_${os.getpid()}_${name}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn p223_payload(tag string, i int) []u8 {
	mut p := 'p223-${tag}-obj-${i}-'.bytes()
	// up to ~70 KB an object, so the entries straddle the base boundary
	p << []u8{len: 1000 + (i * 1093) % 69000, init: u8(`a` + u8(i % 26))}
	return p
}

// p223_sparse writes `payloads` as a pack whose first entry sits at `base`:
// a small pack is written, its body moved to `base` behind a hole, its index
// offsets shifted and its footer rebuilt (filter + CRC block table).
fn p223_sparse(path string, payloads [][]u8, base i64) {
	small := path + '.small'
	write_pack(small, payloads) or { panic(err) }
	data := os.read_bytes(small) or { panic(err) }
	os.rm(small) or {}
	flen := read_u64(data, data.len - 8)
	fstart := data.len - 8 - int(flen)
	count := int(read_u32(data, fstart))
	shift := u64(base - i64(header_size))
	mut footer := []u8{cap: 4 + 44 * count + 4096}
	put_u32(mut footer, u32(count))
	for i in 0 .. count {
		rec := data[fstart + 4 + 44 * i..fstart + 4 + 44 * i + 44]
		footer << rec[..32]
		put_u64(mut footer, read_u64(rec, 32) + shift)
		footer << rec[40..44]
	}
	pack_footer_finish(mut footer, count, pack_filter_kind_xor)
	mut f := os.create(path) or { panic(err) }
	f.write(data[..header_size]) or { panic(err) }
	f.seek(base, .start) or { panic(err) }
	f.write(data[header_size..fstart]) or { panic(err) }
	f.write(footer) or { panic(err) }
	mut tail := []u8{cap: 8}
	put_u64(mut tail, u64(footer.len))
	f.write(tail) or { panic(err) }
	f.close()
}

// p223_read_back answers how many of `payloads` do NOT read back equal
// (an open failure counts all of them, and its error is written to `why`)
fn p223_read_back(path string, payloads [][]u8, packfd bool, why string) int {
	r := open_pack_held(path, packfd) or {
		os.write_file(why, 'open packfd=${packfd}: ${err.msg()}\n') or {}
		return payloads.len
	}
	defer {
		r.close()
	}
	mut bad := 0
	for p in payloads {
		got := r.get(object_name(p)) or {
			bad++
			continue
		}
		if got != p {
			bad++
		}
	}
	return bad
}

fn p223_case(name string, base i64) {
	d := p223_dir(name)
	defer {
		os.rmdir_all(d) or {}
	}
	payloads := []int{len: p223_n, init: index}.map(p223_payload(name, it))
	path := os.join_path(d, 'store-0000.cxpack')
	p223_sparse(path, payloads, base)
	size := os.file_size(path)
	assert size > base, 'the pack passes ${base} B (${size})'
	why := os.join_path(d, 'why.txt')
	bad_fd := p223_read_back(path, payloads, true, why)
	assert bad_fd == 0, '${name} by descriptor: ${bad_fd} of ${p223_n} unequal (${os.read_file(why) or {
		''
	}})'

	bad_map := p223_read_back(path, payloads, false, why)
	assert bad_map == 0, '${name} with CX_2037_PACKFD=0: ${bad_map} of ${p223_n} unequal (${os.read_file(why) or {
		''
	}})'
}

// (a) entries straddle 2^31
fn test_pack_past_2gib_reads_back() {
	p223_case('a2g', i64(1) << 31 - 4096)
}

// (b) entries straddle 2^32, and a pack past 2^32 + 2^31
fn test_pack_past_4gib_reads_back() {
	p223_case('b4g', i64(1) << 32 - 4096)
	p223_case('b6g', (i64(1) << 32) + (i64(1) << 31) - 4096)
}

// (c) a fold whose lower source is a pack past 2 GiB: the merged pack holds
// every object of both, equal
fn test_fold_of_pack_past_2gib_reads_back() {
	d := p223_dir('c')
	defer {
		os.rmdir_all(d) or {}
	}
	big := []int{len: p223_n, init: index}.map(p223_payload('cbig', it))
	upper := []int{len: 16, init: index}.map(p223_payload('cup', it))
	lo := os.join_path(d, 'store-0000.cxpack')
	hi := os.join_path(d, 'store-0001.cxpack')
	p223_sparse(lo, big, i64(1) << 31 - 4096)
	write_pack(hi, upper) or { panic(err) }
	for lean in [false, true] {
		rlo := open_pack_held(lo, true) or {
			assert false, 'fold lean=${lean}: open lower: ${err.msg()}'
			return
		}
		rhi := open_pack_held(hi, true) or {
			rlo.close()
			assert false, 'fold lean=${lean}: open upper: ${err.msg()}'
			return
		}
		out := os.join_path(d, 'merged-${lean}.cxpack')
		mut sc := FoldScratch{}
		n := write_pack_merge_held(out, [rlo, rhi], pack_filter_kind_xor, false, lean, mut sc) or {
			rlo.close()
			rhi.close()
			assert false, 'fold lean=${lean}: ${err.msg()}'
			return
		}
		rlo.close()
		rhi.close()
		assert n == p223_n + 16
		mut all := big.clone()
		all << upper
		why := os.join_path(d, 'why.txt')
		bad := p223_read_back(out, all, true, why)
		assert bad == 0, 'fold lean=${lean}: ${bad} of ${all.len} unequal'
	}
}

// the mapped reader never wraps: a pack past 2 GiB is refused typed, not
// answered 'pack too small'
fn test_mapped_reader_refuses_past_2gib_typed() {
	d := p223_dir('m')
	defer {
		os.rmdir_all(d) or {}
	}
	payloads := []int{len: 4, init: index}.map(p223_payload('m', it))
	path := os.join_path(d, 'store-0000.cxpack')
	p223_sparse(path, payloads, i64(1) << 31 + 4096)
	$if linux || macos {
		open_pack_mapped(path) or {
			assert !err.msg().contains('pack too small'), 'wrapped: ${err.msg()}'
			assert err.msg().contains('2 GiB'), 'untyped: ${err.msg()}'
			return
		}
		// a mapped reader that reads it whole is also an answer
	}
}
