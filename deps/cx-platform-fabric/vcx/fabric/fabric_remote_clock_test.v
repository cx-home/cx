module fabric

import os
import time

// https://github.com/cx-home/cx-platform-fabric/issues/32 — the client's
// deadlines and its write-idle clock are epoch milliseconds, and V's
// time.now() makes them through localtime_r (a TZ lookup, then the local
// time converted back to UTC by unix()): three to five of those a request
// turn, ~4 % of the client thread's samples over 30,000 served publishes on
// box-p. time.utc().unix_milli() is the same number from one clock read.
fn test_the_remote_client_takes_no_local_time_for_its_clocks() {
	src := os.read_file(os.join_path(os.dir(@FILE), 'stdlib_fabric_remote.v')) or { panic(err) }
	mut at := []int{}
	for i, line in src.split_into_lines() {
		if line.contains('time.now()') && !line.trim_space().starts_with('//') {
			at << i + 1
		}
	}
	assert at.len == 0, 'stdlib_fabric_remote.v takes local time (time.now()) at line(s) ${at}: use time.utc()'
}

fn test_utc_and_local_name_the_same_epoch_millisecond() {
	a := time_utc_ms()
	b := time_now_ms()
	c := time_utc_ms()
	assert a <= b + 1 && b <= c + 1, '${a} ${b} ${c}'
}

fn time_utc_ms() i64 {
	return time.utc().unix_milli()
}

fn time_now_ms() i64 {
	return time.now().unix_milli()
}
