module cxstore

import os
import time

// https://github.com/cx-home/cx-platform-store/issues/194 (DESIGN 23:25 ET 12-11,
// design-store151z, issuecomment-7644364242): seal_write mapped the whole
// sealing log (up to 8 MB file-backed) and its resident pages, 0.4 to 8.3 MB,
// set the maxrss peak of the longer `full` run. It reads the log in bounded
// pread windows of 256 KB now, and streams the pack entries out of each one.
//   (1) one seal of a log of at least 4 MB keeps the process's resident growth
//       under 1 MB while it runs (the current resident size, sampled on a
//       second thread from before the seal to its end);
//   (2) the segment it writes is byte-identical to the whole-log seal's
//       (objects smaller and larger than the window, ones that straddle a
//       window's edge).

#include <mach/mach.h>

struct C.mach_task_basic_info {
	virtual_size  u64
	resident_size u64
}

fn C.mach_task_self() u32
fn C.task_info(task u32, flavor int, info voidptr, count &u32) int

// swr_resident — the process's current resident size in bytes (0 where
// unread)
fn swr_resident() i64 {
	$if macos {
		mut info := C.mach_task_basic_info{}
		mut count := u32(C.MACH_TASK_BASIC_INFO_COUNT)
		if C.task_info(C.mach_task_self(), C.MACH_TASK_BASIC_INFO, voidptr(&info), &count) != 0 {
			return 0
		}
		return i64(info.resident_size)
	} $else $if linux {
		s := os.read_file('/proc/self/statm') or { return 0 }
		f := s.split(' ')
		if f.len < 2 {
			return 0
		}
		return f[1].i64() * 4096
	} $else {
		return 0
	}
}

@[heap]
struct SwrSampler {
mut:
	stop    bool
	started bool
	peak    i64
	samples int
}

fn swr_sample(mut s SwrSampler) {
	for !s.stop {
		r := swr_resident()
		if r > s.peak {
			s.peak = r
		}
		s.samples++
		s.started = true
		time.sleep(100 * time.microsecond)
	}
}

fn swr_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_seal_window_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

// swr_payload — object i's bytes: `size` bytes, distinct by i
fn swr_payload(i int, size int) []u8 {
	mut p := '[o i=${i} '.bytes()
	// xorshift letters: the log does not compress them
	mut x := u32(2463534242) ^ u32(i * 2654435761)
	for p.len < size - 1 {
		x ^= x << 13
		x ^= x >> 17
		x ^= x << 5
		p << u8(`a` + u8(x % 26))
	}
	p << `]`
	return p
}

// swr_log — a backend whose active log holds objects of the given sizes,
// rotated out: the seal's spec
fn swr_log(dir string, sizes []int) (&PackObjectBackend, SealSpec) {
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(1 << 30)
	for i, sz in sizes {
		be.put_object(swr_payload(i, sz)) or { panic(err) }
		if i % 64 == 63 {
			be.flush_with_refs('') or { panic(err) }
		}
	}
	be.flush_with_refs('') or { panic(err) }
	spec := be.seal_rotate() or { panic(err) }
	return be, spec
}

fn test_a_seal_of_a_4mb_log_grows_resident_under_1mb_194() {
	$if !(macos || linux) {
		return
	}
	dir := swr_dir('rss')
	defer {
		os.rmdir_all(dir) or {}
	}
	// 1,500 objects of 4 KB: a 6 MB sealing log (at 8 MB, pack_active_seal_bytes,
	// the log seals in line)
	sizes := []int{len: 1500, init: 4096}
	mut be, spec := swr_log(dir, sizes)
	log_bytes := os.file_size(spec.path)
	assert log_bytes >= 4 * 1024 * 1024, 'the sealing log ${spec.path} is ${log_bytes} bytes, ${spec.idx.len()} objects; dir ${os.ls(dir) or {
		[]string{}
	}.map(it + ':' + os.file_size(os.join_path(dir, it)).str())}'
	mut s := &SwrSampler{}
	before := swr_resident()
	t := spawn swr_sample(mut s)
	for !s.started {
		time.sleep(100 * time.microsecond)
	}
	seal_write(spec) or { panic(err) }
	s.stop = true
	t.wait()
	grew := s.peak - before
	assert grew < 1024 * 1024, 'the seal of a ${log_bytes}-byte log grew resident ${grew} bytes (peak of ${s.samples} samples; bar < 1 MB)'
	be.seal_adopt(spec) or { panic(err) }
	be.release()
}

// swr_seal_whole — the seal as main wrote it: the whole log read, every
// object a slice of it
fn swr_seal_whole(spec SealSpec, path string) {
	data := os.read_bytes(spec.path) or { panic(err) }
	keys := spec.idx.li_keys(li_src_mem(data, '')) or { panic(err) }
	mut blobs := [][]u8{}
	for i in 0 .. spec.idx.len() {
		l := spec.idx.loc(i)
		blobs << data[int(l.off)..int(l.off) + l.len]
	}
	_ := write_pack_entries(path, keys, blobs, false, pack_filter_kind_xor, spec.keyed,
		true) or { panic(err) }
}

fn test_the_windowed_seal_writes_the_whole_log_seals_bytes_194() {
	dir := swr_dir('bytes')
	defer {
		os.rmdir_all(dir) or {}
	}
	// small objects, ones past the 256 KB window (one of 1 MB), and sizes
	// that put object edges at every offset of a window's end
	mut sizes := []int{}
	for i in 0 .. 900 {
		sizes << 37 + (i * 977) % 3001
		if i % 150 == 7 {
			sizes << 256 * 1024 + 13
		}
		if i == 400 {
			sizes << 1024 * 1024
		}
	}
	mut be, spec := swr_log(dir, sizes)
	assert spec.idx.len() == sizes.len
	want := os.join_path(dir, 'whole.pack')
	swr_seal_whole(spec, want)
	seal_write(spec) or { panic(err) }
	a := os.read_bytes(want) or { panic(err) }
	b := os.read_bytes(spec.tmp) or { panic(err) }
	assert a.len == b.len, 'windowed seal ${b.len} bytes, whole-log seal ${a.len}'
	assert a == b, 'the windowed seal differs from the whole-log seal'
	be.seal_adopt(spec) or { panic(err) }
	for i, sz in sizes {
		p := swr_payload(i, sz)
		got := be.get_object(object_name(p)) or { panic('object ${i} unreadable from the segment') }
		assert got == p
	}
	be.release()
}
