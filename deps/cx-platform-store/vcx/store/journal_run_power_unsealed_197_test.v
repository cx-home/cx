// vtest retry: 0
@[has_globals]
module store

// journal_run_power_unsealed_197_test.v — cx-platform-store#197 P5 rule 5 (DESIGN-197 addendum 2;
// RULING DECIDE-1 09:22 ET 12-17, condition 1): no flushed record depends on the seal. A journal
// whose worker is held (so its runs stay unsealed) appends until its log holds about 5 MiB, 64
// MiB and the bound (jrun_steady_cap less one page) of unsealed run records; one page at
// `barrier` (a device flush), then pages at `none`; the store is copied at each page after the
// flush (what the device may hold), then closed (the running job is let go, its records stay).
// A power loss is played on the copies as cx-platform-store#214's play does: each 4,096-byte
// block of the log at the form one of the copies holds, or zero past that copy's end. Every
// record up to the flush opens intact and in order, the records that open are a prefix of what
// was written, and the journal takes the next append. The closed store opens with every record.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import rand
import sync.stdatomic

const jpu_page = 200
const jpu_blk = 4096

fn jpu_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jrun_power197_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn jpu_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jpu_close(j cx.Node) {
	_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn jpu_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

fn jpu_page_at(j cx.Node, from int, n int, durability string) {
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')), cx.mk_entry('durability', cx.mk_string(durability))])
	mut sb := []string{cap: n}
	for i in from .. from + n {
		sb << '[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${(i * 37) % 10000}]]]'
	}
	evs := (cx.parse(sb.join(' ')) or { panic('parse') }).elements
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or {
		panic('append-all ${from}')
	}
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
}

fn jpu_copy(from string, to string) {
	os.mkdir_all(to) or { panic(err) }
	for f in os.ls(from) or { panic(err) } {
		src := os.join_path(from, f)
		if os.is_file(src) {
			os.cp(src, os.join_path(to, f)) or { panic(err) }
		}
	}
}

// jpu_have — the records 1..k the journal at url opens with, k the first one missing; each
// one's payload names its own record
fn jpu_have(url string, upto int, what string) int {
	j := jpu_open(url)
	jj, _, _ := jrn_get_open(j)
	first, last := jrn_run_span(jj.store_id, jj.tenant, '')
	assert last == 0 || first == 1, '${what}: span ${first}..${last}'
	assert last <= upto, '${what}: ${last} records, ${upto} were written'
	for seq in 1 .. last + 1 {
		p, _ := jrn_run_payload_at(jj.store_id, jj.tenant, '', seq) or {
			panic('${what}: payload ${seq} of ${last}')
		}
		assert p.contains('[id acct-${seq}]'), '${what}: payload ${seq}: ${p}'
	}
	// the journal goes on
	jpu_page_at(j, last + 1, 1, 'barrier')
	jpu_close(j)
	return last
}

fn jpu_case(target i64, plays int) {
	root := jpu_root('${target >> 20}')
	g_jrun_197_p5 = 1
	defer {
		g_jrun_197_p5 = -1
		stdatomic.store_u64(&g_jrun_bg_hold, 0)
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	dir := os.join_path(root, 's')
	url := 'file://${dir}'
	j := jpu_open(url)
	ms := jpu_ms(j)
	stdatomic.store_u64(&g_jrun_bg_hold, 1) // the first job is held at its start
	mut p := 0
	mut page_b := i64(0)
	for {
		b := ms.obj_pack.run_log_bytes()
		// six pages under the cap: four more follow (the barrier page, a page after each copy) and
		// a flush at the cap seals, joining the job this test holds (it waited forever at 2)
		if b >= target || b + 6 * page_b >= jrun_steady_max() {
			break
		}
		jpu_page_at(j, 1 + p * jpu_page, jpu_page, 'none')
		p++
		page_b = ms.obj_pack.run_log_bytes() / i64(p)
	}
	unsealed := ms.obj_pack.run_log_bytes()
	// (under 8 MiB no seal comes due on a store's first log, #212 P1: no job, every run unsealed)
	held := jrun_bg_get(ms) != unsafe { nil }
	// the device flush, then pages the cache holds
	jpu_page_at(j, 1 + p * jpu_page, jpu_page, 'barrier')
	p++
	flushed := p * jpu_page
	mut copies := []string{}
	for k in 0 .. 3 {
		c := os.join_path(root, 'c${k}')
		jpu_copy(dir, c)
		copies << c
		jpu_page_at(j, 1 + p * jpu_page, jpu_page, 'none')
		p++
	}
	written := p * jpu_page
	left0 := g_jrun_close_left
	jpu_close(j)
	assert g_jrun_close_left - left0 == if held { u64(1) } else { u64(0) }, 'the close did not let the held job go'
	stdatomic.store_u64(&g_jrun_bg_hold, 0)
	// the closed store: every record
	assert jpu_have(url, written + 1, 'closed') == written
	// the power loss: each block of the log as one of the copies holds it (zero past its end)
	mut logs := [][]u8{}
	for c in copies {
		logs << os.read_bytes(os.join_path(c, cxstore_active_name())) or { panic(err) }
	}
	mut kept := []int{}
	for play in 0 .. plays {
		rand.seed([u32(play), u32(197)])
		n := logs.last().len
		mut d := []u8{len: n}
		for at := 0; at < n; at += jpu_blk {
			im := logs[rand.intn(logs.len) or { 0 }]
			end := if at + jpu_blk < n { at + jpu_blk } else { n }
			z := (rand.intn(4) or { 0 }) == 0 && at >= logs[0].len
			for i in at .. end {
				d[i] = if !z && i < im.len { im[i] } else { u8(0) }
			}
		}
		lost := os.join_path(root, 'lost${play}')
		jpu_copy(copies[0], lost)
		os.write_file_array(os.join_path(lost, cxstore_active_name()), d) or { panic(err) }
		have := jpu_have('file://${lost}', written, 'play ${play}')
		assert have >= flushed, 'play ${play}: ${have} records open, ${flushed} were flushed'
		kept << have
		os.rmdir_all(lost) or {}
	}
	eprintln('POWER-UNSEALED-197 ${target >> 20} MiB: a held job ${held}, ${unsealed} B of runs unsealed at the flush, ${flushed} records flushed, ${written} written; ${plays} plays opened with ${kept}')
}

fn cxstore_active_name() string {
	return '.cxpack-active'
}

fn test_a_power_loss_over_5_mib_of_unsealed_runs_keeps_every_flushed_record_197() {
	jpu_case(5 * 1024 * 1024, 12)
}

fn test_a_power_loss_over_64_mib_of_unsealed_runs_keeps_every_flushed_record_197() {
	jpu_case(64 * 1024 * 1024, 4)
}

// The case at the bound appends 128 MiB of records (over 10 min on a debug build at load), so the
// store row runs it only under CX_S197_POWER_BOUND=1; the piece's evidence runs it on a -prod build.
fn test_a_power_loss_at_the_bound_keeps_every_flushed_record_197() {
	if os.getenv('CX_S197_POWER_BOUND') != '1' {
		println('POWER-UNSEALED-197 bound: skipped (CX_S197_POWER_BOUND=1 runs it)')
		return
	}
	jpu_case(jrun_steady_cap, 2)
}
