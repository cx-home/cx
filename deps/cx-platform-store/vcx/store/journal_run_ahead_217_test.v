// vtest retry: 0
module store

// journal_run_ahead_217_test.v — https://github.com/cx-home/cx-platform-store/issues/217: the
// reopen's walk through the log's own chain (jrun_ahead_holds, https://github.com/cx-home/v/issues/125
// S2). The log here is a real one (one stream, one run record a flushed page); the stream's
// sealed run is set by hand, so the two states the issue names are reached directly:
// (1) a sealed run whose head differs from the log's chain at its last seq (a later commit's
//     re-append over a torn tail): the walk must not answer "held" for any record before it,
//     and it does without the head compare;
// (2) a sealed run that ends past the log's last record (its last record missing): every
//     record's walk runs to the log's end with no answer; asked record by record, as the
//     directory load asks, the walk reads at most two log records a record asked about.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

const ja217_pages = 24

fn ja217_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn ja217_ms(j cx.Node) &MemStore {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return store_lookup(jj.store_id) or { panic('store') }
}

// ja217_page — three events appended and flushed: one run record in the log
fn ja217_page(j cx.Node, p int) {
	mut evs := []cx.Node{}
	for k in 0 .. 3 {
		evs << (cx.parse('[fact page=${p} k=${k}]') or { panic('parse') }).elements[0]
	}
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g'))])
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or { panic('append-all') }
	assert !is_err_value(r), render_canonical(r)
	mut ms := ja217_ms(j)
	store_lock_enter(mut ms)
	store_cxpack_flush_at(mut ms) or { panic(err) }
	store_lock_exit(mut ms)
}

// Ja217Rec — one run record of the log as the walk is asked about it
struct Ja217Rec {
	h    JrnRunHead
	dg   []u8   // its last frame's chain hash
	head string // the same as a tag
}

fn ja217_records(mut rr cxstore.RunRecords) []Ja217Rec {
	mut out := []Ja217Rec{}
	for i in 0 .. rr.count() {
		b := (rr.read(i) or { panic('read ${i}') }).clone()
		mut h := JrnRunHead{}
		jrn_run_outline(b, mut h, unsafe { &[]u8(nil) }) or { panic('outline ${i}') }
		out << Ja217Rec{
			h:    h
			dg:   b[h.head_at..h.head_at + h.dlen].clone()
			head: h.head_hash(b)
		}
	}
	return out
}

// ja217_stream — the stream with one sealed run, seqs 1 .. end, its head `head`
fn ja217_stream(end int, head string) &JrnRunStream {
	return &JrnRunStream{
		runs: [
			&JrnRunRef{
				first_seq: 1
				count:     end
				head:      head
				sealed:    'ja217-sealed'
			},
		]
	}
}

fn ja217_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_ja217_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// ja217_case — a store of ja217_pages flushed pages, its log's run records read, `f` asked
fn ja217_case(tag string, f fn (mut rr cxstore.RunRecords, recs []Ja217Rec, skey string)) {
	root := ja217_root(tag)
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := ja217_open('file://${root}/s')
	for p in 0 .. ja217_pages {
		ja217_page(j, p)
	}
	mut ms := ja217_ms(j)
	store_lock_enter(mut ms)
	mut rr := ms.obj_pack.run_records()
	recs := ja217_records(mut rr)
	assert recs.len >= ja217_pages, '${tag}: ${recs.len} run records for ${ja217_pages} flushed pages'
	for k in 1 .. recs.len {
		assert recs[k].h.first_seq == recs[k - 1].h.first_seq + recs[k - 1].h.count, '${tag}: record ${k} does not follow'
	}
	f(mut rr, recs, jrn_run_key(recs[0].h.tenant, recs[0].h.stream))
	rr.close()
	store_lock_exit(mut ms)
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

// (1) the sealed run ends at record k's last seq. With record k's own head every record before
// it is held (the walk works); with another head (record k-1's: a chain that is the log's own up
// to the run's end but not the run's) none is — the asks in log order, one JrunAhead, as the
// directory load makes them.
fn test_a_sealed_head_that_differs_holds_no_record_before_it() {
	ja217_case('head', fn (mut rr cxstore.RunRecords, recs []Ja217Rec, skey string) {
		k := recs.len - 3
		end := recs[k].h.first_seq + recs[k].h.count - 1
		nread := rr.count()
		good := ja217_stream(end, recs[k].head)
		mut a := JrunAhead{}
		for i in 0 .. k {
			assert jrun_ahead_holds(mut rr, good, skey, i, nread, &recs[i].h, recs[i].dg, mut a), 'record ${i}: the run with the log\'s head at seq ${end} holds it'
		}
		bad := ja217_stream(end, recs[k - 1].head)
		mut b := JrunAhead{}
		mut held := []int{}
		for i in 0 .. k {
			if jrun_ahead_holds(mut rr, bad, skey, i, nread, &recs[i].h, recs[i].dg, mut b) {
				held << i
			}
		}
		println('JA-217 head: ${recs.len} records, the run ends at seq ${end} (record ${k}); with another head held ${held.len} of ${k}')
		assert held.len == 0, 'a sealed run whose head differs from the log\'s chain at seq ${end} answered held for records ${held}'
	})
}

// (2) the sealed run ends 50 seqs past the log's last record: no walk can answer. Asked for
// every record in log order (one JrunAhead), the walks read at most two log records a record;
// red: each walk read on to the log's end, n(n-1)/2 reads.
fn test_a_sealed_run_past_the_log_end_reads_each_record_at_most_twice() {
	ja217_case('far', fn (mut rr cxstore.RunRecords, recs []Ja217Rec, skey string) {
		n := recs.len
		end := recs[n - 1].h.first_seq + recs[n - 1].h.count - 1 + 50
		far := ja217_stream(end, recs[n - 1].head)
		mut a := JrunAhead{}
		r0 := g_jrun_ahead_reads
		mut held := 0
		for i in 0 .. n {
			if jrun_ahead_holds(mut rr, far, skey, i, n, &recs[i].h, recs[i].dg, mut a) {
				held++
			}
		}
		reads := g_jrun_ahead_reads - r0
		println('JA-217 far: ${n} records, the run ends at seq ${end} (past the log); ${held} held, ${reads} log records read by the walks (bar ${2 * n})')
		assert held == 0, 'a run past the log end answered held ${held} times'
		assert reads <= u64(2 * n), 'the walks read ${reads} log records for ${n} records asked about (bar ${2 * n})'
	})
}
