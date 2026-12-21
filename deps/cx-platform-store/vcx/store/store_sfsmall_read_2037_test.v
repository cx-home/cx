module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import rand
import time

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(int, &C.rusage) int

fn sfs2_maxrss_mb() f64 {
	mut r := C.rusage{}
	C.getrusage(0, &r)
	return f64(r.ru_maxrss) / 1048576.0
}

// cx-private#2037 P18X kit read (pp2037-p18xa, from pp2037-p8xa's P8X read):
// a CLONE of the 10 M kit (env CX_2037_SFSREAD_KIT; no env: the test does
// nothing) opened read-write — a read-only open neither reads nor writes the
// stored table — with CX_2037_SFPREC / CX_2037_SFSMALL as the env sets them;
// the open's ms, the stack filters' bytes (owned and stored), us a present /
// absent lookup and the capped levels a lookup reads.
fn sfs2_say(s string) {
	println(s)
	p := os.getenv('CX_2037_SFSREAD_OUT')
	if p != '' {
		mut f := os.open_append(p) or { return }
		f.writeln(s) or {}
		f.close()
	}
}

fn sfs2_addr(i int) string {
	return 'sha2-256:' + '${u64(i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
}

fn test_p18x_kit_read() {
	kit := os.getenv('CX_2037_SFSREAD_KIT')
	if kit == '' {
		return
	}
	caps_set_all()
	t0 := time.now()
	h := store_open_impl('file://${kit}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	id := store_handle_of(h) or { panic('handle') }
	mut ms := store_lookup(id) or { panic('store') }
	g_sfp_count = true
	sfs2_say('P18X sfprec=${os.getenv('CX_2037_SFPREC')} sfoff=${os.getenv('CX_2037_SFOFF')} sfsmall=${os.getenv('CX_2037_SFSMALL')} open ${time.since(t0).milliseconds()} ms max-rss after open ${sfs2_maxrss_mb():.1f} MB fpin-bytes ${cold_filter_pinned_bytes()} ${sfs_stats_line()}')
	mut s := ms.cold
	if s.sfilt == unsafe { nil } {
		sfs2_say('P18X refs: no stack filter')
	} else if s.sfilt.pt != unsafe { nil } {
		pt := s.sfilt.pt
		sfs2_say('P18X refs table bytes ${sfp_bytes(pt)} keys ${pt.nkeys} slots ${pt.sname.len} subs ${pt.subs.len} stash ${pt.subs.map(it.stash.len)}')
	} else {
		sfs2_say('P18X refs bloom bytes ${s.sfilt.words.len * 8} keys ${s.sfilt.nkeys}')
	}
	idx := s.capped_idx(store_cold_cap(ms))
	mut pr := 0
	mut pa := 0
	mut ar := 0
	n := 4000
	mut rng := rand.new_default()
	rng.seed([u32(2037), 9])
	fp0 := g_fpin_probes
	ds0 := g_cold_dead_searches
	tp := time.now()
	for _ in 0 .. n {
		l := s.levels[idx[rng.intn(idx.len) or { 0 }]]
		if l.ndo == 0 {
			continue
		}
		k := l.doc_key_at(l.doc_order_rec(rng.intn(l.ndo) or { 0 }))
		s.stats_reset()
		lv, _ := s.doc_lookup(k, s.levels.len)
		assert lv >= 0
		pr += if s.sfilt == unsafe { nil } { s.stats.level_reads } else { s.stats.capped_reads }
		pa++
	}
	pus := f64(time.since(tp).microseconds()) / f64(pa)
	fp1 := g_fpin_probes
	ds1 := g_cold_dead_searches
	ta := time.now()
	absent_keys := []string{len: n, init: sfs2_addr(990_000_000 + index)}
	for i in 0 .. n {
		s.stats_reset()
		s.doc_lookup(absent_keys[i], s.levels.len)
		ar += s.stats.capped_reads
	}
	aus := f64(time.since(ta).microseconds()) / f64(n)
	fp2 := g_fpin_probes
	ds2 := g_cold_dead_searches
	sfs2_say('P18X refs us a lookup: present ${pus:.1f} absent ${aus:.1f}; pinned-filter probes a lookup: present ${f64(fp1 - fp0) / f64(pa):.2f} absent ${f64(fp2 - fp1) / f64(n):.2f}; level reads (stats) present ${f64(pr) / f64(pa):.2f}; removal-list searches a lookup present ${f64(ds1 - ds0) / f64(pa):.2f} absent ${f64(ds2 - ds1) / f64(n):.2f}; removal filters ${g_cold_ddf_mem} B')
	s.stats = unsafe { nil }
	spin := os.getenv('CX_2037_SFSREAD_SPIN').int()
	if spin > 0 {
		pre := []string{len: 200_000, init: sfs2_addr(700_000_000 + index)}
		sfs2_say('P18X SPIN ${os.getpid()} absent lookups for ${spin} s')
		ts := time.now()
		mut k := 0
		for time.since(ts).seconds() < f64(spin) {
			s.doc_lookup(pre[k % pre.len], s.levels.len)
			k++
		}
		per_us := f64(spin) * 1000000.0 / f64(k)
		sfs2_say('P18X SPIN done: ${per_us:.1f} us an absent lookup over ${k}')
		mut ndd := 0
		for l in s.levels {
			if l.ndd > 0 {
				ndd++
			}
		}
		sfs2_say('P18X levels with removals (ndd > 0): ${ndd} of ${s.levels.len}')
	}
	sfs2_say('P18X refs capped levels read: present doc ${f64(pr) / f64(pa):.3f} (${pa}) absent ${f64(ar) / f64(n):.3f} (${n})')
	mut ls := ms.lin_cold
	if ls != unsafe { nil } && ls.sfilt != unsafe { nil } && ls.sfilt.pt != unsafe { nil } {
		pt0 := ls.sfilt.pt
		sfs2_say('P18X lineage table as opened: bytes ${sfp_bytes(pt0)} subs ${pt0.subs.len} job ${ls.sfilt.job != unsafe { nil }}')
		t1 := time.now()
		ls.sfilt_cover(store_cold_cap(ms))
		for ls.sfilt.job != unsafe { nil } {
			sfilt_job_wait(ls.sfilt.job)
			ls.sfilt_cover(store_cold_cap(ms))
		}
		sfs2_say('P18X lineage rebuild waited ${time.since(t1).milliseconds()} ms')
	}
	if ls != unsafe { nil } && ls.sfilt != unsafe { nil } {
		if ls.sfilt.pt != unsafe { nil } {
			pt := ls.sfilt.pt
			sfs2_say('P18X lineage table bytes ${sfp_bytes(pt)} keys ${pt.nkeys} slots ${pt.sname.len} subs ${pt.subs.len}')
		} else {
			sfs2_say('P18X lineage bloom bytes ${ls.sfilt.words.len * 8} keys ${ls.sfilt.nkeys}')
		}
	}
	sfs2_say('P18X sfprec-bytes (both tables) ${stdatomic_sfp_bytes()} fpin-bytes ${cold_filter_pinned_bytes()} max-rss ${sfs2_maxrss_mb():.1f} MB ${sfs_stats_line()}')
	sfs2_call_close(h)
}

fn sfs2_call_close(h cx.Node) {
	r := store_stdlib_builtin_inner('store-close', [h]) or { return }
	_ = r
}

fn stdatomic_sfp_bytes() u64 {
	return g_sfp_bytes
}
