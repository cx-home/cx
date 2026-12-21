module main

import os
import time
import testenv

// native_cache_large_dir_test.v — cx-core-code#359: a server written in CX
// missed its first requests by seconds while the native tier loaded libraries
// it had just built, on a machine whose native cache (<cache>/cx-native/, one
// flat directory nothing evicts from) held ~390,000 entries. The frame is
// dlopen -> dyld mapSegments -> fcntl, the kernel registering the code
// signature of a library file it has not seen before, and its cost follows
// the entry count of the directory the file sits in: a fresh cc -O2 library
// in a directory of 400,000 entries loaded in 777-854 ms on a quiet box-p
// (2.7-4.1 s on box-2), in a small directory or a SUBdirectory of the big one
// in 100-117 ms (pc359-p1a 16:04 ET 12-06, core-seat80 16:01). In the server
// one such load holds dyld's loader lock, so every other thread's dlopen —
// a request's — waits behind it.
//
// The test builds a unit once in a private cache, then times a new process
// that loads that library from the cache as a file the kernel has not seen
// (rewritten under the same name: a new inode, so its signature is
// registered again, as for a library just built): first in the cache as
// built, then with the cache's directory padded to 400,000 empty entries (the
// issue's shape). It looks for the libraries anywhere under cx-native/, so
// it reads the time of a load, not where the tier keeps the file. The bar:
// the padded load's process time is within 2x the unpadded one plus 150 ms —
// the fix puts the library in a small directory, so the padding should cost
// nothing (100-117 ms against 100-109 measured), and the margin covers a
// loaded box; before the fix the padding adds 680+ ms on box-p and 2.5+ s on
// box-2.
//
// cx-private#2179: the three small loads ran first, then the padding (minutes
// in a full suite), then the three padded loads, so the two sides were read
// under different load. In box-2's whole suites the padded median read 1053 ms
// against 313 and 1558 against 381, and both files passed alone. An
// instruction count does not see this cost (52-54 M with the fault and
// without it, box-2): the wait is in the kernel's registration of the file. So
// the clock stays, and the reads change: two caches, one padded, loaded in
// turn, each side's cost its least of lcd_reads. Load only ever adds to a
// wall time, so the least read is the one nearest the load's own cost.
//
// A CONTROL holds the reads to their purpose: the same library then sits in
// the padded directory itself (its subdirectory made a link to it), which is
// the fault, and its least load must read OVER the bar, or the test fails as
// unable to see the fault (box-2, load1 11: 140 ms small, 160 ms padded,
// 1270-4410 ms with the fault).

const lcd_program = '[?def sq (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$sq \$i]]]] [init 0]]]
{one: [\$go 200]}'

const lcd_pad = 400000
const lcd_reads = 7

fn lcd_in_tree() bool {
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

fn lcd_run(home string, prog string) (string, i64) {
	cx := testenv.cx_bin()
	t0 := time.ticks()
	r :=
		os.execute('env -u XDG_CACHE_HOME HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TCC=0 CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} --allow-read ${os.quoted_path(prog)} 2>&1')
	ms := time.ticks() - t0
	assert r.exit_code == 0, r.output
	return r.output, ms
}

// lcd_refresh rewrites the library as a new file of the same name and bytes:
// the kernel has not registered its signature yet
fn lcd_refresh(lib string) {
	b := os.read_bytes(lib) or { panic(err) }
	tmp := '${lib}.lcd'
	os.write_file_array(tmp, b) or { panic(err) }
	os.chmod(tmp, 0o755) or { panic(err) }
	os.rename(tmp, lib) or { panic(err) }
}

// LcdSide: a cache's home and the one library in it (found before the padding:
// a walk of the padded directory is 400,000 stats)
struct LcdSide {
	home string
	lib  string
}

// lcd_load times one new process that loads the cache's library as a file the
// kernel has not seen
fn lcd_load(side LcdSide, prog string) (i64, string) {
	lcd_refresh(side.lib)
	o, t := lcd_run(side.home, prog)
	assert o.contains('{one: '), o
	assert o.contains('.dylib'), 'the run loaded no library: ${o}'
	return t, o
}

fn lcd_cache(home string) string {
	return os.join_path(home, '.cache', 'cx-native')
}

// lcd_pair loads from A and from B in turn, lcd_reads times each, the side
// that goes first changing every round: each side's least time, all the reads
// and the last output of B
fn lcd_pair(a LcdSide, b LcdSide, prog string) (i64, i64, string, string) {
	mut xa := []i64{}
	mut xb := []i64{}
	mut out := ''
	for i in 0 .. lcd_reads {
		if i % 2 == 0 {
			t, _ := lcd_load(a, prog)
			xa << t
		}
		t, o := lcd_load(b, prog)
		xb << t
		out = o
		if i % 2 == 1 {
			u, _ := lcd_load(a, prog)
			xa << u
		}
	}
	reads := '${xa} against ${xb}'
	xa.sort()
	xb.sort()
	return xa[0], xb[0], reads, out
}

fn test_a_library_loads_from_a_cache_of_400000_entries_as_fast_as_from_a_small_one() {
	$if !macos {
		return
	}
	if !lcd_in_tree() {
		return
	}
	root := os.join_path(os.temp_dir(), 'cx_nlcd_${os.getpid()}')
	os.rmdir_all(root) or {}
	home := os.join_path(root, 'small')
	padded := os.join_path(root, 'padded')
	os.mkdir_all(home) or { panic(err) }
	os.mkdir_all(padded) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	prog := os.join_path(root, 'lcd.cx')
	os.write_file(prog, lcd_program) or { panic(err) }
	mut sides := []LcdSide{}
	for h in [home, padded] {
		built, _ := lcd_run(h, prog)
		assert built.contains('{one: '), built
		libs := os.walk_ext(lcd_cache(h), '.dylib')
		assert libs.len == 1, 'the run built ${libs.len} libraries, not one: ${libs} ${built}'
		sides << LcdSide{
			home: h
			lib:  libs[0]
		}
	}
	// one cache's directory padded as a long-lived machine's grows: entries
	// no lookup names
	cache := lcd_cache(padded)
	t0 := time.ticks()
	for i in 0 .. lcd_pad {
		mut f := os.create(os.join_path(cache, '${u64(i) * 0x9E3779B97F4A7C15:016x}.pad')) or {
			panic(err)
		}
		f.close()
	}
	padms := time.ticks() - t0
	small, big, reads, bout := lcd_pair(sides[0], sides[1], prog)
	bar := 2 * small + 150
	println('native_cache_large_dir: least load process ${small} ms in the cache as built, ${big} ms with ${lcd_pad} entries beside it (bar ${bar} ms; padding took ${padms} ms): ${reads}')
	assert big <= bar, 'a library in a cache of ${lcd_pad} entries loaded in ${big} ms against ${small} ms (bar ${bar}): ${reads}\n${bout}'
	// the control: the library in the padded directory itself
	sub := os.dir(sides[1].lib)
	assert sub != cache, 'the tier keeps ${sides[1].lib} in the flat cache directory'
	for f in os.ls(sub) or { panic(err) } {
		os.rename(os.join_path(sub, f), os.join_path(cache, f)) or { panic(err) }
	}
	os.rmdir(sub) or { panic(err) }
	os.symlink('.', sub) or { panic(err) }
	csmall, cbig, creads, _ := lcd_pair(sides[0], sides[1], prog)
	cbar := 2 * csmall + 150
	println('native_cache_large_dir: control, the library among the ${lcd_pad} entries: ${cbig} ms against ${csmall} ms (bar ${cbar} ms): ${creads}')
	assert cbig > cbar, 'the control met the bar, so these reads cannot see the fault: ${cbig} ms against ${csmall} ms (bar ${cbar}): ${creads}'
}
