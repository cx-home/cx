module store

import os
import time

// cx-platform-store#59 (write-1 p99): the daemon stamps every frame it serves (`heard` before the
// lock, `last_seen` after the verb, `fed` once the answer is written) with the wall clock in unix
// milliseconds. time.now().unix_milli() on macOS reads the local zone twice — darwin_now calls
// localtime_r, and Time.unix converts back through time.offset, a second localtime_r — and
// localtime_r's notify_check_tz took ~0.3 ms on about one write in eleven: 317 of the reader
// thread's 1,129 samples in reference#22's write-1 on box-p (store 63f8b9f), as many as the ~1,000
// writes over 0.4 ms times their excess. A unix stamp does not depend on the zone, so the serve
// path reads it from the UTC clock.

fn test_sx_now_ms_is_the_unix_clock_in_ms() {
	a := time.utc().unix_milli()
	n := sx_now_ms()
	b := time.utc().unix_milli()
	assert n >= a && n <= b, 'sx_now_ms ${n} outside [${a}, ${b}]'
	// the same instant as the local clock's unix stamp (the zone does not move it)
	l := time.now().unix_milli()
	assert l - n >= 0 && l - n < 1000, 'local ${l} vs sx_now_ms ${n}'
}

fn test_serve_path_reads_no_local_clock() {
	src := os.read_file(os.join_path(os.dir(@FILE), 'store_xsp_serve.v')) or {
		assert false, 'read store_xsp_serve.v: ${err}'
		return
	}
	mut hits := []string{}
	for i, line in src.split_into_lines() {
		if line.contains('time.now().unix') {
			hits << '${i + 1}: ${line.trim_space()}'
		}
	}
	assert hits.len == 0, 'store_xsp_serve.v stamps through the local zone:\n${hits.join('\n')}'
}
