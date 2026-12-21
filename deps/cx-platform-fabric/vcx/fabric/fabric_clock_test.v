module fabric

import time

// cx-platform-fabric#11 (box-p p8: ~0.9 us a frame of a connection's reader,
// under srv.mu, in localtime_r and its way back): the fabric daemon's
// millisecond stamps (a connection's last-seen and created, the liveness
// sweep, a pending request's age) read the wall clock as UTC (fs_now_ms) —
// the instant time.now().unix_milli() names, with no conversion to local
// calendar time and back a frame.

fn test_the_daemons_millisecond_stamp_is_the_instant_the_local_clock_names() {
	for _ in 0 .. 50 {
		a := time.now().unix_milli()
		b := fs_now_ms()
		c := time.now().unix_milli()
		assert b >= a && b <= c, 'fs_now_ms ${b} outside [${a}, ${c}]'
		time.sleep(time.millisecond)
	}
}

fn test_a_connections_stamps_and_the_sweepers_clock_are_one_clock() {
	// what the reader stamps (c.last_seen = fs_now_ms()) is what the liveness
	// sweep subtracts from (now := fs_now_ms()): a stamp is never ahead of it
	stamp := fs_now_ms()
	assert fs_now_ms() - stamp >= 0
	assert fs_now_ms() - stamp < 1000
}
