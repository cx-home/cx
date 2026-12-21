module cxstore

import os
import sync
import sync.stdatomic
import time

// durability.c.v — the store's commit durability levels (W1-DUR, RULED
// 2026-10-14: cx-private#784 row W1; store.md §10.1).
//
// The store is power-loss durable BY DEFAULT on every OS. A commit's level is
// one of three, like RocksDB's WriteOptions.sync:
//   full    — the DEFAULT. The commit's bytes are on media when it returns:
//             macOS F_FULLFSYNC (fsync there leaves them in the drive's cache;
//             RocksDB and SQLite's fullfsync make the same call), fsync
//             elsewhere.
//   barrier — a NAMED opt-in. macOS F_BARRIERFSYNC: the commit is ordered after
//             every earlier write and crash-consistent, but the last commits
//             may be lost on power loss. fsync elsewhere.
//   background — a NAMED opt-in (DUR-1, store.md §10.1). No device flush at
//             the commit: it returns with its bytes in the OS page cache, as
//             `none`, and the store's background flusher makes one `full`
//             flush of its logs at most every flush-interval-ms (default 100,
//             MongoDB's journal commitIntervalMs): a power loss loses at most
//             the commits of the last interval and one flush, a process crash
//             none.
//   none    — a NAMED opt-in. No device flush: the bytes are in the OS page
//             cache when the commit returns (a process crash keeps them, a
//             power loss or kernel panic may not).
// A group commit flushes once per batch at the STRONGEST level any of its
// commits asked for (Durability's order: full < barrier < background < none,
// so the strongest is the minimum).
pub enum Durability {
	full
	barrier
	background
	nosync // spelled `none` (durability_parse / name); `none` is a V keyword
}

$if macos {
	#include <fcntl.h>
}

fn C.fcntl(fd int, cmd int, arg ...voidptr) int

// durability_parse reads a level's name; none for anything else (the caller
// refuses it — a misspelt level never silently weakens a commit).
pub fn durability_parse(s string) ?Durability {
	return match s {
		'full' { Durability.full }
		'barrier' { Durability.barrier }
		'background' { Durability.background }
		'none' { Durability.nosync }
		else { none }
	}
}

// name — the level's spelling (durability_parse's inverse).
pub fn (d Durability) name() string {
	return match d {
		.full { 'full' }
		.barrier { 'barrier' }
		.background { 'background' }
		.nosync { 'none' }
	}
}

// durability_strongest — the stronger of two levels (a batch's level).
pub fn durability_strongest(a Durability, b Durability) Durability {
	return if int(a) < int(b) { a } else { b }
}

// The device-flush calls made, by kind (tests and rows read them; one
// process-wide count, never per store).
struct SyncCounts {
mut:
	full    u64
	barrier u64
	fsync   u64
}

const sync_counts = &SyncCounts{}

// sync_count_full / sync_count_barrier / sync_count_fsync — the calls made so
// far: F_FULLFSYNC, F_BARRIERFSYNC and plain fsync (a fallback included).
pub fn sync_count_full() u64 {
	return stdatomic.load_u64(unsafe { &u64(&sync_counts.full) })
}

pub fn sync_count_barrier() u64 {
	return stdatomic.load_u64(unsafe { &u64(&sync_counts.barrier) })
}

pub fn sync_count_fsync() u64 {
	return stdatomic.load_u64(unsafe { &u64(&sync_counts.fsync) })
}

fn sync_plain(fd int) bool {
	sync_by_file_note(fd, 'fsync')
	stdatomic.add_u64(unsafe { &u64(&sync_counts.fsync) }, 1)
	return sync_device_skipped() || C.fsync(fd) == 0
}

// ---- the device flush left out (https://github.com/cx-home/cx-platform-store/issues/178) ----
//
// sync_device_off(true) .. sync_device_off(false): every flush the process makes
// runs the store's whole path (its level, its defer scope and covering wait, its
// counters and by-file notes) and answers as made; only the kernel call that
// drains the device (F_FULLFSYNC, F_BARRIERFSYNC, fsync) is not made. Off unless
// a test turns it on: one atomic load a flush. A test turns it on where its
// subject is not the device: a crash simulated by cutting a file (the bytes a
// reopen reads are the file's, flushed or not), a heap or count read over many
// puts. On macOS each F_FULLFSYNC holds every other write of the file system
// behind it, so a test making thousands of them stalled every test beside it in
// the store's test-v pool (a crash loop 22 s alone, 232 s beside one).
struct SyncDeviceOff {
mut:
	on u64
}

const sync_device_off_state = &SyncDeviceOff{}

pub fn sync_device_off(on bool) {
	stdatomic.store_u64(unsafe { &u64(&sync_device_off_state.on) }, if on { u64(1) } else { u64(0) })
}

@[inline]
fn sync_device_skipped() bool {
	return stdatomic.load_u64(unsafe { &u64(&sync_device_off_state.on) }) != 0
}

// durable_sync makes the bytes written to `fd` durable at level `d`; false
// when the flush failed. On macOS a file system that does not support
// F_FULLFSYNC / F_BARRIERFSYNC (a network or FAT volume answers ENOTSUP or
// EINVAL) falls back to fsync, as SQLite's fullfsync does: the strongest flush
// that file system offers, never none.
pub fn durable_sync(fd int, d Durability) bool {
	return durable_sync_on(fd, d, 0)
}

// durable_sync_on is durable_sync with the device of `fd`'s file known to the
// caller (sync_dev_of's answer; 0 reads it): a group-commit leader's log is
// on one device for the store's life, and the fstat that named it was ~1.5 %
// of a 1-writer append's thread (cx-private#2037 P32X)
pub fn durable_sync_on(fd int, d Durability, dev_known u64) bool {
	// `background`: the store's flusher makes the flush (DUR-1)
	if d == .nosync || d == .background {
		return true
	}
	// cx-platform-store#151 P1: inside a background job's level scope a flush is
	// made at the job's level when that is weaker (sync_level_begin)
	if stdatomic.load_u64(&sync_defer.lscopes) != 0 {
		if lv := sync_level_of_thread() {
			if int(lv) > int(d) && lv != .background {
				if lv == .nosync {
					return true
				}
				return durable_sync_on(fd, lv, dev_known)
			}
		}
	}
	$if macos {
		if d == .full {
			// cx-platform-store#60: a background job's flush waits for the
			// device flush its store's flusher makes next (sync_defer_begin)
			w := sync_defer_wait_of_thread()
			if w > 0 && sync_full_covered(fd, w) {
				return true
			}
			dev := if dev_known != 0 { dev_known } else { sync_dev_of(fd) }
			t := sync_full_begun(dev)
			if sync_device_skipped() || C.fcntl(fd, C.F_FULLFSYNC) == 0 {
				stdatomic.add_u64(unsafe { &u64(&sync_counts.full) }, 1)
				sync_by_file_note(fd, 'full')
				sync_full_ended(dev, t)
				return true
			}
			return sync_plain(fd)
		}
		if sync_device_skipped() || C.fcntl(fd, C.F_BARRIERFSYNC) == 0 {
			stdatomic.add_u64(unsafe { &u64(&sync_counts.barrier) }, 1)
			sync_by_file_note(fd, 'barrier')
			return true
		}
		return sync_plain(fd)
	} $else {
		return sync_plain(fd)
	}
}

// image_sync hands a background job's file to the device without draining the
// drive's cache: a seal's segment, a checkpoint's images and its manifest temp.
// Nothing names such a file until the job's adoption renames it into place,
// and the job flushes its LAST file `full` first (store.md §10.1, "One device
// flush per background job"). On macOS that F_FULLFSYNC drains the drive's
// cache of every file the job wrote before it, so the job pays one device
// flush, not one per file: each one queues the writers' own commit flushes
// behind it (cx-private#784 W1). Elsewhere fsync is the device flush already.
pub fn image_sync(fd int) bool {
	// cx-platform-store#151 P1: a job of a store whose commits asked `none`
	// since its last job hands nothing to the device (sync_level_begin)
	if stdatomic.load_u64(&sync_defer.lscopes) != 0 {
		if lv := sync_level_of_thread() {
			if lv == .nosync {
				return true
			}
		}
	}
	return sync_plain(fd)
}

// ---- one device flush an interval (cx-platform-store#60) -------------------
//
// On macOS an F_FULLFSYNC drains the drive's cache whole: every write the
// device already holds, of any file, is on media when it returns ("One device
// flush per background job", store.md §10.1, rests on the same fact). It also
// holds every other write to the file system behind it for its few
// milliseconds, so each one a store makes while writers commit is a stall for
// all of them. A store at `background` already makes one every flush
// interval; its background jobs (a seal, a checkpoint, a fold) made one each
// beside it.
//
// A thread inside a DEFER SCOPE (sync_defer_begin .. sync_defer_end: a
// background job of a store whose flusher runs) asks for a `full` flush the
// same way, durable_sync(fd, .full), and gets the same answer — the bytes are
// on media when it returns — but does not make the device flush itself: it
// hands its file to the device (plain fsync) and waits for a device flush of
// the same device that BEGAN after that, made by any thread of the process
// (the flusher's next pass). It makes its own after the scope's longest wait,
// or at once while any thread says it is waiting on a job (sync_hurry_enter:
// a join under the op-lock, a close), so nothing ever waits on a flusher that
// is not there. Elsewhere `full` is a plain fsync already and the scope
// changes nothing.
@[heap]
struct SyncDefer {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	tids  []u64 // the threads inside a defer scope
	waits []int // ... and each scope's longest wait, ms
	devs  []u64 // the devices a `full` flush was made on
	begun []u64 // ... the `full` flushes begun on each
	ended []u64 // ... and the highest of them that has ended
	// atomics
	scopes  u64 // tids.len (the fast path reads it without the lock)
	waiting u64 // threads waiting for a covering flush now
	hurry   u64 // threads that say: do not wait, flush
	covered u64 // deferred flushes a later device flush covered
	owned   u64 // deferred flushes the waiter made itself in the end
	// cx-platform-store#151 P1: the threads inside a job LEVEL scope and each
	// scope's level (sync_level_begin); lscopes = ltids.len, read lock-free
	ltids   []u64
	levels  []Durability
	lscopes u64
}

const sync_defer = &SyncDefer{}

fn C.pthread_self() voidptr

fn sync_tid() u64 {
	$if windows {
		return 0
	} $else {
		return u64(C.pthread_self())
	}
}

// sync_defer_begin — the calling thread's `full` flushes wait for a covering
// device flush, each at most max_wait_ms (a value under 1 opens no scope).
pub fn sync_defer_begin(max_wait_ms int) {
	if max_wait_ms < 1 {
		return
	}
	mut d := unsafe { sync_defer }
	tid := sync_tid()
	d.mu.@lock()
	d.tids << tid
	d.waits << max_wait_ms
	stdatomic.store_u64(&d.scopes, u64(d.tids.len))
	d.mu.unlock()
}

// sync_defer_end closes the calling thread's scope (a no-op without one).
pub fn sync_defer_end() {
	mut d := unsafe { sync_defer }
	if stdatomic.load_u64(&d.scopes) == 0 {
		return
	}
	tid := sync_tid()
	d.mu.@lock()
	for i := d.tids.len - 1; i >= 0; i-- {
		if d.tids[i] == tid {
			d.tids.delete(i)
			d.waits.delete(i)
			break
		}
	}
	stdatomic.store_u64(&d.scopes, u64(d.tids.len))
	d.mu.unlock()
}

// sync_level_begin — cx-platform-store#151 P1 (store.md §10.1): the calling
// thread runs a background job (a seal, a checkpoint, a fold) of a store whose
// commits asked at most `level` since its last job of that kind; its flushes
// are made at that level when it is weaker than the one asked — `none`: no
// device flush and no fsync; `barrier`: F_BARRIERFSYNC. `full` and
// `background` open no scope: the job flushes as before.
pub fn sync_level_begin(level Durability) {
	if level == .full || level == .background {
		return
	}
	mut d := unsafe { sync_defer }
	tid := sync_tid()
	d.mu.@lock()
	d.ltids << tid
	d.levels << level
	stdatomic.store_u64(&d.lscopes, u64(d.ltids.len))
	d.mu.unlock()
}

// sync_level_end closes the calling thread's level scope (a no-op without one).
pub fn sync_level_end() {
	mut d := unsafe { sync_defer }
	if stdatomic.load_u64(&d.lscopes) == 0 {
		return
	}
	tid := sync_tid()
	d.mu.@lock()
	for i := d.ltids.len - 1; i >= 0; i-- {
		if d.ltids[i] == tid {
			d.ltids.delete(i)
			d.levels.delete(i)
			break
		}
	}
	stdatomic.store_u64(&d.lscopes, u64(d.ltids.len))
	d.mu.unlock()
}

fn sync_level_of_thread() ?Durability {
	mut d := unsafe { sync_defer }
	tid := sync_tid()
	mut lv := ?Durability(none)
	d.mu.@lock()
	for i, t in d.ltids {
		if t == tid {
			lv = d.levels[i]
		}
	}
	d.mu.unlock()
	return lv
}

fn sync_defer_wait_of_thread() int {
	mut d := unsafe { sync_defer }
	if stdatomic.load_u64(&d.scopes) == 0 {
		return 0
	}
	tid := sync_tid()
	mut w := 0
	d.mu.@lock()
	for i, t in d.tids {
		if t == tid {
			w = d.waits[i]
		}
	}
	d.mu.unlock()
	return w
}

// sync_dev_of — the device a descriptor's file is on, plus one (0: unknown,
// which no flush covers).
pub fn sync_dev_of(fd int) u64 {
	st := C.stat{}
	if unsafe { C.fstat(fd, &st) } != 0 {
		return 0
	}
	return u64(st.st_dev) + 1
}

fn sync_dev_slot(mut d SyncDefer, dev u64) int {
	for i, x in d.devs {
		if x == dev {
			return i
		}
	}
	d.devs << dev
	d.begun << u64(0)
	d.ended << u64(0)
	return d.devs.len - 1
}

// sync_full_begun / sync_full_ended bracket a `full` device flush: the ticket
// is the count of flushes begun on the device, this one included.
fn sync_full_begun(dev u64) u64 {
	if dev == 0 {
		return 0
	}
	mut d := unsafe { sync_defer }
	d.mu.@lock()
	i := sync_dev_slot(mut d, dev)
	d.begun[i]++
	t := d.begun[i]
	d.mu.unlock()
	return t
}

fn sync_full_ended(dev u64, ticket u64) {
	if dev == 0 {
		return
	}
	mut d := unsafe { sync_defer }
	d.mu.@lock()
	i := sync_dev_slot(mut d, dev)
	if ticket > d.ended[i] {
		d.ended[i] = ticket
	}
	d.mu.unlock()
}

// sync_full_state — (flushes begun, the highest ended) on a device.
fn sync_full_state(dev u64) (u64, u64) {
	mut d := unsafe { sync_defer }
	d.mu.@lock()
	i := sync_dev_slot(mut d, dev)
	b, e := d.begun[i], d.ended[i]
	d.mu.unlock()
	return b, e
}

// sync_full_seen_dev — (`full` device flushes begun, the highest of them
// ended) on a device as sync_dev_of names it; (0, 0) for an unknown one.
// cx-private#2037 P33X: a checkpoint job reads it before its last flush and
// again when it names its files, so a test asserts the order — a device flush
// begun after the job's last write ended before anything names that write.
pub fn sync_full_seen_dev(dev u64) (u64, u64) {
	if dev == 0 {
		return 0, 0
	}
	return sync_full_state(dev)
}

// sync_full_seen — the device of fd's file (sync_dev_of) and sync_full_seen_dev's
// pair on it
pub fn sync_full_seen(fd int) (u64, u64, u64) {
	dev := sync_dev_of(fd)
	b, e := sync_full_seen_dev(dev)
	return dev, b, e
}

// sync_full_covered — the deferred `full` flush of fd: hand the file to the
// device, then wait for a device flush that began after that and has ended.
// False when the caller must flush for itself: the plain sync failed, the
// device is unknown, a thread hurries the jobs, or max_wait_ms passed.
fn sync_full_covered(fd int, max_wait_ms int) bool {
	mut d := unsafe { sync_defer }
	dev := sync_dev_of(fd)
	if dev == 0 || stdatomic.load_u64(&d.hurry) != 0 || !sync_plain(fd) {
		stdatomic.add_u64(&d.owned, 1)
		return false
	}
	b0, _ := sync_full_state(dev)
	stdatomic.add_u64(&d.waiting, 1)
	t0 := time.sys_mono_now()
	mut ok := false
	for {
		_, e := sync_full_state(dev)
		if e > b0 {
			ok = true
			break
		}
		if stdatomic.load_u64(&d.hurry) != 0
			|| (time.sys_mono_now() - t0) / 1000000 >= max_wait_ms {
			break
		}
		time.sleep(500 * time.microsecond)
	}
	stdatomic.sub_u64(&d.waiting, 1)
	if ok {
		stdatomic.add_u64(&d.covered, 1)
	} else {
		stdatomic.add_u64(&d.owned, 1)
	}
	return ok
}

// sync_deferred_waiting — threads waiting for a covering device flush now (a
// flusher with nothing of its own to flush makes one for them).
pub fn sync_deferred_waiting() u64 {
	return stdatomic.load_u64(unsafe { &u64(&sync_defer.waiting) })
}

// sync_hurry_enter / sync_hurry_exit bracket a wait ON a background job (a
// join under the op-lock, a close, an open waiting out a fold): while any
// thread is inside, a deferred flush is made by its own thread at once.
pub fn sync_hurry_enter() {
	stdatomic.add_u64(unsafe { &u64(&sync_defer.hurry) }, 1)
}

pub fn sync_hurry_exit() {
	stdatomic.sub_u64(unsafe { &u64(&sync_defer.hurry) }, 1)
}

// sync_count_covered / sync_count_owned — deferred `full` flushes a later
// device flush covered, and those the waiter made itself in the end.
pub fn sync_count_covered() u64 {
	return stdatomic.load_u64(unsafe { &u64(&sync_defer.covered) })
}

pub fn sync_count_owned() u64 {
	return stdatomic.load_u64(unsafe { &u64(&sync_defer.owned) })
}

// ---- flushes by file (cx-platform-store#151 piece P1) ----------------------
//
// sync_by_file_begin .. sync_by_file_end count the flushes this process makes
// by kind ('full' = F_FULLFSYNC, 'barrier' = F_BARRIERFSYNC, 'fsync' = plain
// fsync, a fallback included) and by the flushed file's CLASS: its name with
// each run of digits written N (`store-12.cxpack` -> `store-N.cxpack`). Off
// unless a test turns it on: one atomic load a flush when off. A flush whose
// file cannot be named (no F_GETPATH / /proc) counts under the class '?'.

// One process-wide table (a const pointer, as sync_counts: the cx binary is
// built without -enable-globals, so no __global here).
struct SyncByFile {
mut:
	on u64
	mu &sync.Mutex = sync.new_mutex()
	m  map[string]int
}

const sync_by_file = &SyncByFile{}

$if macos {
	#include <sys/param.h>
}

// sync_path_of — the path of the file `fd` is open on ('' when it cannot be read)
fn sync_path_of(fd int) string {
	$if macos {
		mut buf := []u8{len: C.MAXPATHLEN + 1}
		if C.fcntl(fd, C.F_GETPATH, buf.data) != 0 {
			return ''
		}
		return unsafe { cstring_to_vstring(&char(buf.data)) }
	} $else $if linux {
		return os.real_path('/proc/self/fd/${fd}')
	} $else {
		return ''
	}
}

// sync_file_class — a file name with each run of digits written N
pub fn sync_file_class(path string) string {
	name := path.all_after_last('/')
	if name == '' {
		return '?'
	}
	mut c := []u8{cap: name.len}
	for ch in name.bytes() {
		if ch >= `0` && ch <= `9` {
			if c.len == 0 || c.last() != `N` {
				c << `N`
			}
		} else {
			c << ch
		}
	}
	return c.bytestr()
}

fn sync_by_file_note(fd int, kind string) {
	if stdatomic.load_u64(unsafe { &u64(&sync_by_file.on) }) == 0 {
		return
	}
	key := kind + ' ' + sync_file_class(sync_path_of(fd))
	mut t := unsafe { sync_by_file }
	t.mu.lock()
	t.m[key]++
	t.mu.unlock()
}

// sync_by_file_begin starts a count of the flushes by kind and file class
// (tests; cx-platform-store#151 P1)
pub fn sync_by_file_begin() {
	mut t := unsafe { sync_by_file }
	t.mu.lock()
	t.m = map[string]int{}
	t.mu.unlock()
	stdatomic.store_u64(unsafe { &u64(&sync_by_file.on) }, 1)
}

// sync_by_file_end ends the count and answers it: 'full <class>' -> flushes
pub fn sync_by_file_end() map[string]int {
	stdatomic.store_u64(unsafe { &u64(&sync_by_file.on) }, 0)
	mut t := unsafe { sync_by_file }
	t.mu.lock()
	m := t.m.clone()
	t.mu.unlock()
	return m
}
