module store

// cx-platform-store#99 (put-docs vs SQLite: time open at 1M 1.094x and 10M
// 1.052x; the design on cx-platform-store#99, issuecomment-7346287876): with
// the collector off the native and walker builds tie — the cost is the 6.2 KB
// of collected memory a put-docs call allocates a document, from the calling
// thread and the ~30 workers it starts. Slice 0, the census: always-on
// counters say which phase allocated each byte (store_put_docs_alloc.v), and
// they account for the whole call — their sum is the call's gc_total_allocated
// within 2 %. The table this test prints is the census the later slices'
// ceilings are set from (prep, cold reads, staging, commit+parts, merges,
// lineage, in bytes a document).
//
// The shape: put-docs calls of 10,000 rows of w26's shape (five fields, each a
// string scalar as `[?str …]` hands it to put-docs), with aliases, into a
// fresh local columnar warehouse (parquet, durability none). Two tables: call 3
// alone, and the steady state a 10M load pays — the mean of calls 9..48 of a
// 48-call run (level merges and the lineage sweep fall every few commits), with
// the min / max call total. The workers a call leaves running (merge jobs, the
// lineage sweep) finish and charge their bytes before each read.
import code { caps_set_all }
import cx
import os
import time

const pa99_rows = 10_000
const pa99_calls = 48
const pa99_steady_from = 9 // calls 9..48 (1-based) make the steady table
const pa99_steady_ceiling = 1400.0 // B a document, the pacing rule's (1,247 at store99/kit2)

// pa99_doc is row i of w26.cx's put-docs batch: its fields string scalars, as
// `[?str …]` builds them (a parsed row takes another prep lane)
fn pa99_doc(i int) cx.Node {
	statuses := ['new', 'paid', 'shipped', 'closed']
	fields := [['customer', 'customer-${i % 100000}'], ['total', '${(i * 7) % 100000}.${i % 100}'],
		['status', statuses[i % 4]], ['updated_at', '2026-10-${i % 28 + 1}T12:${i % 60}:00Z']]
	mut items := []cx.Node{cap: fields.len}
	for kv in fields {
		items << cx.mk_element(cx.Element{
			name:  kv[0]
			items: [cx.mk_string(kv[1])]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'row'
		attrs: [cx.Attribute{
			name:  'id'
			value: cx.sv_of('${i}')
		}]
		items: items
	})
}

fn pa99_batch(from int, n int) (cx.Node, cx.Node) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		docs << pa99_doc(i)
		names << cx.mk_string('orders/${i}')
	}
	return store_seq(docs), cx.mk_map([sw_kv('aliases', store_seq(names)),
		sw_kv('durability', cx.mk_string('none'))])
}

// pa99_settle waits for the workers a call left running to charge their bytes
fn pa99_settle() {
	for _ in 0 .. 50_000 {
		if store_put_alloc_bg == 0 {
			return
		}
		time.sleep(200 * time.microsecond)
	}
	panic('a put-docs worker stayed in flight for 10 s')
}

fn pa99_vgc() bool {
	$if vgc ? {
		return true
	} $else {
		return false
	}
}

fn test_the_put_docs_census_accounts_for_the_whole_call_99() {
	// one comptime branch for the body: store_columnar_open exists only under
	// -d cxstore_columnar (cx-platform-store#95)
	$if cxstore_columnar ? {
		if !pa99_vgc() {
			eprintln("put-docs census: SKIP — gc_thread_allocated is a thread's own count only under vgc")
			return
		}
		caps_set_all()
		dir := os.join_path(os.temp_dir(), 'cx_alloc99_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		path := os.join_path(dir, 'orders.parquet')
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		_, _, ok := store_get_open(h)
		assert ok
		// each call's batch is built before its read: generating it is not the call's
		mut phase := [][]u64{len: pa99_calls}
		mut totals := []u64{len: pa99_calls}
		mut colls := []u64{len: pa99_calls}
		for b in 0 .. pa99_calls {
			seq, opts := pa99_batch(b * pa99_rows, pa99_rows)
			pa99_settle()
			c0 := store_put_alloc_snapshot()
			k0 := store_put_alloc_calls
			g0 := gc_cycles()
			t0 := gc_total_allocated()
			r := store_stdlib_builtin('store-put-docs', [h, seq, opts]) or {
				panic('store-put-docs returned none')
			}
			pa99_settle()
			t1 := gc_total_allocated()
			g1 := gc_cycles()
			c1 := store_put_alloc_snapshot()
			assert store_seq_items(r).len == pa99_rows
			assert store_put_alloc_calls == k0 + 1, 'call ${b + 1} ran its meter ${store_put_alloc_calls - k0} times (want once)'
			phase[b] = []u64{len: put_alloc_phases, init: c1[index] - c0[index]}
			totals[b] = t1 - t0
			colls[b] = g1 - g0
		}
		// table 1: call 3 alone
		t3, gap3 := pa99_table('call 3 of ${pa99_calls}', phase[2..3], totals[2..3], colls[2..3])
		// table 2: the steady state, the mean over calls 9..48
		lo := pa99_steady_from - 1
		ts, gaps := pa99_table('mean of calls ${pa99_steady_from}..${pa99_calls}', phase[lo..],
			totals[lo..], colls[lo..])
		println(t3)
		println(ts)
		store_stdlib_builtin('store-close', [h]) or { panic('store-close returned none') }
		assert gap3 <= 2.0, 'call 3: the census is ${gap3:.2f} % apart from gc_total_allocated (bar 2 %)\n${t3}'
		assert gaps <= 2.0, 'calls ${pa99_steady_from}..${pa99_calls}: the census is ${gaps:.2f} % apart from gc_total_allocated (bar 2 %)\n${ts}'
		// the pacing rule (store.md §6.1, cx-platform-store#99): a steady bulk call allocates at
		// most pa99_steady_ceiling B of collected memory a document
		mut steady := u64(0)
		for t in totals[lo..] {
			steady += t
		}
		per_doc := f64(steady) / f64((pa99_calls - lo) * pa99_rows)
		assert per_doc <= pa99_steady_ceiling, 'calls ${pa99_steady_from}..${pa99_calls}: a steady call allocates ${per_doc:.0f} B a document (ceiling ${pa99_steady_ceiling})\n${ts}'
	}
}

// pa99_table renders the census of the calls given (bytes a document) and
// answers how far, in %, the phases' sum is from the calls' gc_total_allocated
fn pa99_table(what string, phase [][]u64, totals []u64, colls []u64) (string, f64) {
	n := f64(phase.len) * pa99_rows
	mut table := 'put-docs census (cx-platform-store#99), ${what}, ${pa99_rows} w26 rows a call with aliases, local columnar parquet, durability none:\n'
	mut sum := u64(0)
	for i in 0 .. put_alloc_phases {
		mut d := u64(0)
		for p in phase {
			d += p[i]
		}
		sum += d
		table += '  ${put_alloc_names[i]:-13s} ${d:12} B  ${f64(d) / n:8.0f} B a document\n'
	}
	mut total := u64(0)
	mut lo := totals[0]
	mut hi := totals[0]
	for t in totals {
		total += t
		lo = if t < lo { t } else { lo }
		hi = if t > hi { t } else { hi }
	}
	mut gcs := u64(0)
	for g in colls {
		gcs += g
	}
	table += '  ${'counted':-13s} ${sum:12} B  ${f64(sum) / n:8.0f} B a document\n'
	table += '  ${'call total':-13s} ${total:12} B  ${f64(total) / n:8.0f} B a document (gc_total_allocated)\n'
	if totals.len > 1 {
		table += '  call total min / max: ${f64(lo) / pa99_rows:.0f} / ${f64(hi) / pa99_rows:.0f} B a document over ${totals.len} calls\n'
	}
	gap := if sum > total { sum - total } else { total - sum }
	pct := if total > 0 { f64(gap) * 100.0 / f64(total) } else { 100.0 }
	table += '  collections: ${gcs}; counted is ${pct:.2f} % apart from the call total (bar 2 %)'
	return table, pct
}
