module store

import os
import time
import cx
import code { caps_set_all, is_err_value, render_canonical }

// store_group_compact_test.v — distributed_store.md §5.2 Compaction and
// "An image plus the log after it" (cx-private#784, decision 179 (a)): a
// daemon's journal group compacts its log from images, keeping a bounded
// tail, so a voter's log on media does not grow with the group's history
// (box-1's 10 M-entry row: 11-22 GB of group log a voter beside the journal
// it duplicates); a backup named on the compacted group starts with an image
// and restores from the image plus the log after it, hash for hash the live
// journal. The daemon's own group path (store_group_serve_start) over a
// file:// mount, one voter, the group log at durability none (the test's
// pace; the compaction does not depend on it).

const gc_entries = 100_000
const gc_writers = 8
// the log a compacted voter keeps: the tail (4,096 entries of ~600 bytes,
// ~2.5 MB) plus one rewrite's slack (the host rewrites past 4 MiB and twice
// the live bytes); the whole history is ~60 MB
const gc_log_bound = i64(16) * 1024 * 1024

fn gc_root(tag string) string {
	return os.join_path(os.temp_dir(), 'cx_grp_compact_${tag}_${os.getpid()}')
}

fn gc_cfg(root string, backup string) XspConfig {
	return XspConfig{
		groups: [
			XspGroup{
				name:           'g'
				node:           1
				mount:          'm'
				tenant:         't'
				dir:            os.join_path(root, 'log')
				backup:         backup
				voters:         [XspGroupVoter{
					id: 1
				}]
				log_durability: .nosync
			},
		]
	}
}

fn gc_start(root string, backup string) &GroupServe {
	local := store_open_impl('file://${root}/store', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	mut gs := store_group_serve_start(gc_cfg(root, backup), ServeContext{
		mounts: {
			'm': local
		}
	}) or { panic(err) }
	mut h := gs.host
	h.quiet = true
	for _ in 0 .. 500 {
		st := h.status('g') or { GroupStatus{} }
		if st.leaseholder {
			return gs
		}
		time.sleep(10 * time.millisecond)
	}
	panic('group g elected no leaseholder in 5 s')
}

// a journal append of entry `i` on stream s<w> under the client's request id `rid`:
// ~600 bytes, as a client's
fn gc_append_rid(w int, i int, rid string) []u8 {
	ev := cx.parse('[ev w="${w}" i="${i}" pad="${'x'.repeat(320)}"]') or { panic('ev') }
	attr := cx.mk_map([cx.mk_entry('actor', cx.mk_string('alice')),
		cx.mk_entry('authority', cx.mk_string('test')), cx.mk_entry('stream', cx.mk_string('s${w}'))])
	return '[journal-append group=g tenant=t rid="${rid}" [event::bytes 0x${sxj_image(ev.elements[0])}] [attribution::bytes 0x${sxj_image(attr)}]]'.bytes()
}

// `writers` threads append `per` entries each at the leaseholder; the count applied
fn gc_load(mut gs GroupServe, writers int, per int, base int) int {
	return gc_load_t(mut gs, writers, per, base, 30 * time.second)
}

// gc_load with each append's first answer awaited at most `first` (a client that
// stops waiting: https://github.com/cx-home/cx-platform-store/issues/202)
fn gc_load_t(mut gs GroupServe, writers int, per int, base int, first time.Duration) int {
	mut h := gs.host
	mut ths := []thread int{}
	for w in 0 .. writers {
		ths << spawn fn [mut h, w, per, base, first] () int {
			mut ok := 0
			for i in 0 .. per {
				// a client's append: an answer that does not come in time is asked again
				// with the same request id, which the group applies once and answers with
				// the entry it appended then (distributed_store.md §5.2)
				data := gc_append_rid(w, base + i, 'gc-${w}-${base + i}')
				mut wait := first
				for _ in 0 .. 8 {
					r := h.propose_stamped('g', data, wait, GrpHlc{}) or {
						wait = 30 * time.second
						continue
					}
					if r.contains('[entry') {
						ok++
					}
					break
				}
			}
			return ok
		}()
	}
	mut total := 0
	for o in ths.wait() {
		total += o
	}
	return total
}

fn gc_log_size(root string) i64 {
	return i64(os.file_size(os.join_path(root, 'log', 'group.log')))
}

fn gc_heads(mut gs GroupServe) []cx.Node {
	mut gj := gs.journals['g'] or { panic('no journal') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	h := gj.attach() or { panic(err) }
	return grp_pitr_heads(h)
}

fn gc_text(heads []cx.Node) string {
	return heads.map(render_canonical(it)).join(' ')
}

fn test_a_compacted_group_keeps_a_bounded_log_and_restores_from_an_image_plus_its_tail() {
	caps_set_all()
	root := gc_root('a')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	per := gc_entries / gc_writers
	mut gs := gc_start(root, '')
	t0 := time.now()
	n := gc_load(mut gs, gc_writers, per, 0)
	assert n == gc_entries, '${n} of ${gc_entries} appends applied'
	eprintln('  ${gc_entries} appends in ${time.since(t0).seconds():.1f} s')
	// the compaction runs on the voter's own pace: give it a moment
	for _ in 0 .. 300 {
		if gc_log_size(root) < gc_log_bound {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	size := gc_log_size(root)
	eprintln('  group log ${size} bytes after ${gc_entries} entries (bound ${gc_log_bound})')
	assert size < gc_log_bound, 'the group log holds ${size} bytes after ${gc_entries} entries: it was not compacted (bound ${gc_log_bound})'
	// the journal holds every entry
	for w in 0 .. gc_writers {
		assert gs.stream_head('g', 's${w}') == per
	}
	mut h := gs.host
	h.stop()
	// the daemon restarts on its compacted log with a backup named: the backup
	// starts with an image, then the log after it
	backup := 'file://${root}/backup/store'
	gs = gc_start(root, backup)
	for w in 0 .. gc_writers {
		assert gs.stream_head('g', 's${w}') == per, 'stream s${w} after the restart on the compacted log'
	}
	m := gc_load(mut gs, gc_writers, 10, per)
	assert m == gc_writers * 10
	live := gc_heads(mut gs)
	applied := gs.applied_index('g')
	// the backup reaches the applied index (a segment every 500 ms)
	mut reached := false
	for _ in 0 .. 600 {
		bh := jrn_open([store_str(backup), store_str(grp_pitr_tenant), cx.mk_map([
			cx.mk_entry('create', cx.mk_string('false')),
			cx.mk_entry('read-only', cx.mk_string('true')),
		])]) or { cx.mk_empty_map() }
		if !is_err_value(bh) && bh.is_element() {
			head := jrn_head([bh, store_str('g')]) or { cx.mk_empty_map() }
			if grp_pitr_segment_last(head) >= applied {
				reached = true
				break
			}
		}
		time.sleep(100 * time.millisecond)
	}
	h = gs.host
	h.stop()
	assert reached, 'the backup of the compacted group never reached index ${applied}'
	mut at := cx.Element{
		name: 'at'
	}
	for hd in live {
		e := hd.element()
		at.items << cx.mk_element(cx.Element{
			name:  'head'
			attrs: [cx.Attribute{
				name:  'stream'
				value: cx.sv_of(e.attr('stream'))
			}, cx.Attribute{
				name:  'seq'
				value: cx.sv_of(e.attr('seq'))
			}]
		})
	}
	dest := store_open_impl('file://${root}/dest/store', '', '', false, true, map[string]string{})
	r := store_group_restore([store_str(backup), store_str('g'), dest, cx.mk_element(at)]) or {
		panic('group-restore answered none')
	}
	assert !is_err_value(r), render_canonical(r)
	re := r.element()
	assert re.name == 'group-restored'
	got := re.items.filter(it.is_element() && it.element().name == 'head')
	assert gc_text(got) == gc_text(live), 'restored ${gc_text(got)}\nlive ${gc_text(live)}'
}

// https://github.com/cx-home/cx-platform-store/issues/202: the 100,000-append read once
// counted 99,992, eight answers past their 30 s deadline. A deadline is the client's
// wait, not the append: an append whose answer came too late still applies. Planted
// here as a client that waits no time for its first answer — every entry reaches the
// journal, and the load's count must still be every append.
fn test_an_append_answered_past_its_deadline_is_counted_once_202() {
	caps_set_all()
	root := gc_root('d')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	writers := 4
	per := 250
	mut gs := gc_start(root, '')
	n := gc_load_t(mut gs, writers, per, 0, time.Duration(1))
	// the entries settle: each stream's head reaches its count, or stays short
	mut heads := []i64{len: writers}
	for _ in 0 .. 300 {
		for w in 0 .. writers {
			heads[w] = gs.stream_head('g', 's${w}')
		}
		if heads.all(it >= per) {
			break
		}
		time.sleep(20 * time.millisecond)
	}
	eprintln('  gc202: ${n} of ${writers * per} appends answered in time; stream heads ${heads}')
	for w in 0 .. writers {
		assert heads[w] == per, 'stream s${w} holds ${heads[w]} of ${per} entries (an append lost, or applied twice)'
	}
	assert n == writers * per, '${n} of ${writers * per} appends counted: an append answered past its deadline is not counted, though it applied'
	mut h := gs.host
	h.stop()
}
