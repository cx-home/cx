module cxstore

import os
import time

// cx-platform-store#60 (store.md §10.1, "One device flush an interval"): a
// thread inside a defer scope (a background job of a store whose flusher
// runs) asks for a `full` flush and makes no device flush itself: it hands
// its file to the device and returns once a device flush of the same device
// that began after that has ended. It makes its own after the scope's longest
// wait, or at once while a thread waits on a job (sync_hurry_enter). Each
// F_FULLFSYNC holds every other write to the file system behind it, so a
// store's jobs each making one beside the flusher's stalled its writers once
// more a job.

fn sd_file(tag string) (os.File, string) {
	p := os.join_path(os.temp_dir(), 'cx_sync_defer_${tag}_${os.getpid()}')
	mut f := os.create(p) or { panic(err) }
	f.write_string('some bytes of ${tag}\n') or { panic(err) }
	f.flush()
	return f, p
}

struct SdOut {
	ok bool
	ms i64
}

// a job: one `full` flush of fd inside a scope of max_wait_ms
fn sd_job(fd int, max_wait_ms int) SdOut {
	sync_defer_begin(max_wait_ms)
	t0 := time.sys_mono_now()
	ok := durable_sync(fd, .full)
	ms := (time.sys_mono_now() - t0) / 1000000
	sync_defer_end()
	return SdOut{ok, ms}
}

fn sd_wait_waiting(n u64) bool {
	t0 := time.sys_mono_now()
	for sync_deferred_waiting() != n {
		if (time.sys_mono_now() - t0) / 1000000 > 2000 {
			return false
		}
		time.sleep(200 * time.microsecond)
	}
	return true
}

fn test_a_deferred_full_flush_is_covered_by_the_next_device_flush() {
	$if !macos {
		return
	}
	mut a, pa := sd_file('a')
	mut b, pb := sd_file('b')
	defer {
		a.close()
		b.close()
		os.rm(pa) or {}
		os.rm(pb) or {}
	}
	full0 := sync_count_full()
	cov0 := sync_count_covered()
	own0 := sync_count_owned()
	th := spawn sd_job(a.fd, 5000)
	assert sd_wait_waiting(1), 'the job is not waiting for a device flush'
	time.sleep(30 * time.millisecond)
	assert sync_deferred_waiting() == 1, 'the job stopped waiting with no device flush made'
	assert sync_count_full() == full0, 'a deferred flush made ${sync_count_full() - full0} device flush(es) of its own'
	// the flusher's pass: one `full` flush of another file on the device
	assert durable_sync(b.fd, .full)
	r := th.wait()
	assert r.ok, 'the covered flush answered false'
	assert sync_count_full() == full0 + 1, 'job and pass made ${sync_count_full() - full0} device flushes'
	assert sync_count_covered() == cov0 + 1 && sync_count_owned() == own0
	assert sync_deferred_waiting() == 0
}

fn test_a_device_flush_begun_before_the_file_was_handed_over_covers_nothing() {
	$if !macos {
		return
	}
	mut a, pa := sd_file('early')
	mut b, pb := sd_file('early_b')
	defer {
		a.close()
		b.close()
		os.rm(pa) or {}
		os.rm(pb) or {}
	}
	dev := sync_dev_of(a.fd)
	assert dev != 0 && dev == sync_dev_of(b.fd)
	// a device flush under way when the job hands its file over
	early := sync_full_begun(dev)
	cov0 := sync_count_covered()
	th := spawn sd_job(a.fd, 5000)
	assert sd_wait_waiting(1)
	sync_full_ended(dev, early)
	time.sleep(30 * time.millisecond)
	assert sync_deferred_waiting() == 1, 'a device flush that began before the job\'s plain sync covered it'
	assert sync_count_covered() == cov0
	assert durable_sync(b.fd, .full)
	r := th.wait()
	assert r.ok && sync_count_covered() == cov0 + 1
}

fn test_a_deferred_flush_is_made_by_its_thread_after_the_longest_wait() {
	$if !macos {
		return
	}
	mut a, pa := sd_file('late')
	defer {
		a.close()
		os.rm(pa) or {}
	}
	full0 := sync_count_full()
	own0 := sync_count_owned()
	r := sd_job(a.fd, 40)
	assert r.ok
	assert r.ms >= 40, 'the job waited ${r.ms} ms of its 40'
	assert sync_count_full() == full0 + 1, 'no device flush was made for a job nothing covered'
	assert sync_count_owned() == own0 + 1
}

fn test_a_hurried_deferred_flush_is_made_at_once() {
	$if !macos {
		return
	}
	mut a, pa := sd_file('hurry')
	mut b, pb := sd_file('hurry_b')
	defer {
		a.close()
		b.close()
		os.rm(pa) or {}
		os.rm(pb) or {}
	}
	full0 := sync_count_full()
	th := spawn sd_job(a.fd, 20000)
	assert sd_wait_waiting(1)
	// a join under the op-lock: the job must not wait for a flusher
	sync_hurry_enter()
	r := th.wait()
	assert r.ok && r.ms < 5000, 'a hurried job waited ${r.ms} ms'
	assert sync_count_full() == full0 + 1
	// while a thread hurries, a job that starts flushes for itself too
	r2 := sd_job(b.fd, 20000)
	assert r2.ok && r2.ms < 5000 && sync_count_full() == full0 + 2
	sync_hurry_exit()
}

fn test_a_thread_outside_a_scope_flushes_as_before() {
	mut a, pa := sd_file('plain')
	defer {
		a.close()
		os.rm(pa) or {}
	}
	sync_defer_end() // no scope: nothing
	sync_defer_begin(0) // a wait under 1 opens none
	n0 := sync_count_full() + sync_count_fsync()
	assert durable_sync(a.fd, .full)
	assert sync_count_full() + sync_count_fsync() == n0 + 1
	assert sync_deferred_waiting() == 0
}
