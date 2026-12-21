// http_hot_width_test.v — cx-private#1910: the serve path's hot width W (the
// executors kept awake for throughput) follows the jobs the pool runs. Short
// jobs are per-request overhead, and every awake executor adds to it (the
// echo row at 8 executors: 51 us CPU per request at W=8, 39 us at W=4, 31 us
// at one executor; W=3 34.7-38.0 us against W=4's 38.8-40.4), so a window of
// short jobs sets W to half less an eighth (8 -> 3); long jobs need the
// cores (a ~40x-echo handler: 17.8k req/s at W=8, 11.2k at W=4), so a window
// of long jobs restores it. CX_HTTP_HOT pins W (wmin == wmax).
module main

import cxnet

fn test_short_jobs_narrow_the_width() {
	// 2,000 jobs at 20 us each in the window
	assert cxnet.dispatch_width_for(8, 2000 * 20_000, 2000, 2, 8) == 3
	assert cxnet.dispatch_width_for(3, 2000 * 20_000, 2000, 2, 8) == 3
	assert cxnet.dispatch_width_for(4, 2000 * 20_000, 2000, 2, 4) == 2
	assert cxnet.dispatch_width_for(6, 500 * 99_000, 500, 2, 6) == 3
}

fn test_long_jobs_restore_the_width() {
	assert cxnet.dispatch_width_for(4, 50 * 380_000, 50, 2, 8) == 8
	assert cxnet.dispatch_width_for(8, 50 * 380_000, 50, 2, 8) == 8
}

fn test_between_the_thresholds_the_width_holds() {
	assert cxnet.dispatch_width_for(3, 100 * 150_000, 100, 2, 8) == 3
	assert cxnet.dispatch_width_for(8, 100 * 150_000, 100, 2, 8) == 8
}

fn test_the_floor_and_a_pinned_width() {
	// half of 2 is 1, under the floor of 2
	assert cxnet.dispatch_width_for(2, 1000 * 10_000, 1000, 2, 2) == 2
	assert cxnet.dispatch_width_for(3, 1000 * 10_000, 1000, 2, 3) == 2
	// CX_HTTP_HOT=8: min == max, never moved
	assert cxnet.dispatch_width_for(8, 1000 * 10_000, 1000, 8, 8) == 8
	// one executor
	assert cxnet.dispatch_width_for(1, 1000 * 10_000, 1000, 1, 1) == 1
}

fn test_an_idle_window_keeps_the_width() {
	assert cxnet.dispatch_width_for(8, 0, 0, 2, 8) == 8
	assert cxnet.dispatch_width_for(3, 0, 0, 2, 8) == 3
}
