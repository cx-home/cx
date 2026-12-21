module store

import sync

// distributed_store.md §5.2 Writing (cx-platform-store#18): an append costs
// one flush depth. A voter applies the committed entries it already holds on
// media before it writes the next batch, so an entry that committed while
// the last batch was flushing is answered before the next flush, not after
// it. An entry the batch itself brings, or one at or past a cut the batch
// makes, or any entry of a batch that installs an image, waits for the flush.

// the order of a host's flushes and applies
@[heap]
struct AeLog {
mut:
	mu     &sync.Mutex = sync.new_mutex()
	events []string
	// on the next flush, hand this proposal to the host (it lands while the
	// flush is under way)
	arm    string
	host   &GroupHost = unsafe { nil }
}

fn (mut l AeLog) add(s string) {
	l.mu.@lock()
	l.events << s
	l.mu.unlock()
}

@[heap]
struct AeDisk {
mut:
	data []u8
	log  &AeLog = unsafe { nil }
}

fn (mut d AeDisk) read_all() ![]u8 {
	return d.data.clone()
}

fn (mut d AeDisk) append_flush(rec []u8) ! {
	d.data << rec
	mut l := d.log
	if l.arm != '' && l.host != unsafe { nil } {
		mut h := l.host
		data := l.arm
		l.arm = ''
		h.submit('g', data.bytes()) or { panic(err) }
		l.add('flush (${data} proposed meanwhile)')
		return
	}
	l.add('flush')
}

fn (mut d AeDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d AeDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d AeDisk) close() {}

struct AeNull {}

fn (mut n AeNull) send(to u32, payload []u8) {}

fn test_an_entry_on_media_applies_before_the_next_batch_flushes() {
	mut log := &AeLog{}
	mut disk := &AeDisk{
		data: grp_log_magic.bytes()
		log:  log
	}
	mut h := group_host_open_on(1, disk, GrpCfg{}, AeNull{}, fn [mut log] (g string, e GrpEntry) string {
		log.add('apply ${e.data.bytestr()}')
		return 'ok'
	}, 3) or { panic(err) }
	h.quiet = true
	// the group is added on the test's own clock, never the real one: add_group
	// reads time.sys_mono_now(), which V counts from the process start on macOS
	// but from the boot on Linux (CLOCK_MONOTONIC), so a group added at the real
	// clock and ticked from 0 never reached its election on Linux
	// (cx-platform-store#71). t0 is a Linux-like reading: an hour after a boot.
	t0 := i64(3_600_000_000_000)
	h.add_group_at('g', [u32(1)], 0, t0)
	log.host = h
	// a single voter elects itself and takes the lease
	mut now := t0
	for _ in 0 .. 5000 {
		now += 1_000_000
		h.tick_at(now)
		h.drain() or { panic(err) }
		st := h.status('g') or { GroupStatus{} }
		if st.leaseholder {
			break
		}
	}
	st := h.status('g') or { panic('no group') }
	assert st.leaseholder, 'the single voter holds the lease'
	h.drain() or { panic(err) }
	log.mu.@lock()
	log.events = []string{}
	log.mu.unlock()
	// e1 is proposed; while its batch flushes, e2 is proposed. e1 commits on
	// that flush (one voter), so the next batch carries e2 to write and e1 to
	// apply: e1 is on media and applies first
	log.arm = 'e2'
	mut w1 := h.submit('g', 'e1'.bytes()) or { panic(err) }
	h.drain() or { panic(err) }
	done1, res1, err1 := w1.answer()
	assert done1 && err1 == '' && res1 == 'ok', 'e1 answered: ${done1} ${res1} ${err1}'
	assert log.events == ['flush (e2 proposed meanwhile)', 'apply e1', 'flush', 'apply e2'], '${log.events}'
}

// the selection itself: the committed prefix at or below what is on media,
// cut by the batch's own truncation, none with an image
fn test_the_early_prefix_is_what_is_on_media() {
	es := [u64(5), 6, 7, 8].map(GrpEntry{
		index: it
		kind:  .data
	})
	assert grp_apply_early(GrpReady{ committed: es }, 0) == 0
	assert grp_apply_early(GrpReady{ committed: es }, 6) == 2
	assert grp_apply_early(GrpReady{ committed: es }, 8) == 4
	assert grp_apply_early(GrpReady{ committed: es }, 100) == 4
	// a batch that cuts the log at 7 replaces entries 7 and up: they wait
	assert grp_apply_early(GrpReady{ committed: es, truncate_from: 7 }, 8) == 2
	// a batch that installs an image applies nothing early
	assert grp_apply_early(GrpReady{
		committed: es
		snapshot:  GrpSnapshot{
			index: 4
		}
	}, 8) == 0
	// what is on media after a batch: an image, then a cut, then the entries
	assert grp_durable_after(GrpReady{}, 9) == 9
	assert grp_durable_after(GrpReady{ truncate_from: 7 }, 9) == 6
	assert grp_durable_after(GrpReady{
		truncate_from: 7
		entries:       [GrpEntry{
			index: 7
		}, GrpEntry{
			index: 8
		}]
	}, 9) == 8
	assert grp_durable_after(GrpReady{
		snapshot: GrpSnapshot{
			index: 20
		}
	}, 9) == 20
}
