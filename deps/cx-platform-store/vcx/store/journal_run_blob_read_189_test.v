module store

// https://github.com/cx-home/cx-platform-store/issues/189 (the guard's file:// laned read): a
// sealed run's object read (store_get_blob_local) allocated about twice the object, since its
// integrity rehash hashed a copy of the whole object (raw.bytes()). The read now allocates the
// object and little more: at most 1.25 times the object and 512 B, read on journals of 1,500,
// 4,500 and 12,000 sealed records (RULING QUAL-1). A sealed run's whole read (object, inflate,
// frames) is at most 400 B a frame: its frames keep their payloads in the body inflated for it.
import code { caps_set_all }
import compress.zlib
import cx
import os

const jbr189_tenant = 'acme'

// a sealed run read, per frame: was 828 B on the guard's shape (the object copied twice,
// inflated by doubling, every payload copied out of the body)
const jbr189_run_frame_max = 400.0

fn jbr189_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(jbr189_tenant)]) or {
		panic('open ${url}')
	}
	return j
}

fn jbr189_append(j cx.Node, i int) {
	ev := (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [qty ${i * 7}]] [amount ${i}]]') or {
		panic('parse')
	}).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('service:a')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none')),
	])
	journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
}

fn test_a_sealed_run_object_reads_within_a_quarter_over_its_bytes_189() {
	root := os.join_path(os.temp_dir(), 'cx_jbr189_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		g_jrn_run_lane = false
	}
	mut rows := []string{}
	mut fails := []string{}
	for n in [1500, 4500, 12000] {
		j := jbr189_open('file://${root}/s${n}')
		for i in 1 .. n + 1 {
			jbr189_append(j, i)
		}
		jj, _, _ := jrn_get_open(j)
		mut ms := store_lookup(jj.store_id) or { panic('store') }
		store_cxpack_seal_log(mut ms) or { panic(err) }
		store_seal_join(mut ms) or { panic(err) }
		cat := jrun_catalog(mut ms) or { panic(err) }
		assert cat.len > 0, '${n} records: no run object sealed'
		mut worst := 0.0
		mut worst_run := 0.0
		mut wrow := ''
		for c in cat {
			_ := store_get_blob_local(ms, c.key) or { panic(err) }
			gc_collect()
			a0 := gc_total_allocated()
			raw := store_get_blob_local(ms, c.key) or { panic(err) }
			a1 := gc_total_allocated()
			bound := u64(f64(raw.len) * 1.25) + 512
			ratio := f64(a1 - a0) / f64(raw.len)
			if ratio > worst {
				worst = ratio
				wrow = '${c.count} records, object ${raw.len} B: ${a1 - a0} B'
			}
			if a1 - a0 > bound {
				fails << '${n}: a run of ${c.count} records, object ${raw.len} B, read in ${a1 - a0} B (bound ${bound} B)'
			}
			// a real seal's blob inflates exactly as compress.zlib inflates it
			hb := jrun_blob_magic.len
			if raw[hb] == jrun_form_zlib {
				want := zlib.decompress(raw[hb + 1..].bytes()) or { panic(err) }
				assert (jrun_blob_decode(raw) or { panic(err) }) == want, '${n}: a sealed run inflates otherwise than compress.zlib'
			}
			// the run itself: its object read, inflated and its frames decoded — warm, as the
			// object read above is: a get-blob no longer fills the page cache for it
			// (https://github.com/cx-home/cx-platform-store/issues/200), so a run read warms it
			_ := jrun_sealed_read_n(ms, c.key, c.count) or { panic(err) }
			gc_collect()
			r0 := gc_total_allocated()
			run := jrun_sealed_read_n(ms, c.key, c.count) or { panic(err) }
			r1 := gc_total_allocated()
			assert run.frames.len == c.count
			per := f64(r1 - r0) / f64(c.count)
			if per > worst_run {
				worst_run = per
			}
			if per > jbr189_run_frame_max {
				fails << '${n}: a sealed run of ${c.count} records read in ${r1 - r0} B, ${per:.0f} B a frame (bound ${jbr189_run_frame_max:.0f})'
			}
		}
		rows << '${n}: a sealed run read at most ${worst_run:.0f} B a frame'
		rows << '${n} records, ${cat.len} run objects, the worst ${wrow}'
		journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	}
	println('JBR-189 store_get_blob_local bytes: ${rows.join('; ')}')
	assert fails.len == 0, 'a run object reads in at most 1.25 x its bytes + 512 B: ${fails.join('; ')}'
}

// a one-frame run (an entry appended after the last seal, its own log record) reads its
// frame from a fresh record read: the frame keeps its payload in that record's bytes, not
// a copy of them (the guard's 1,779 one-frame entries read 1,005 B a find each)
const jbr189_one_frame_max = u64(940)

fn test_a_one_frame_run_find_keeps_its_payload_in_the_record_189() {
	root := os.join_path(os.temp_dir(), 'cx_jbr189o_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		g_jrn_run_lane = false
	}
	mut rows := []string{}
	mut fails := []string{}
	for n in [40, 200, 1000] {
		j := jbr189_open('file://${root}/o${n}')
		for i in 1 .. 101 {
			jbr189_append(j, i)
		}
		jj, _, _ := jrn_get_open(j)
		mut ms := store_lookup(jj.store_id) or { panic('store') }
		store_cxpack_seal_log(mut ms) or { panic(err) }
		store_seal_join(mut ms) or { panic(err) }
		for i in 101 .. 101 + n {
			jbr189_append(j, i)
		}
		sid := jj.store_id
		tn := jj.tenant
		for s in 101 .. 101 + n {
			_, _ := jrn_run_find(sid, tn, '', s) or { panic('find ${s}') }
		}
		gc_collect()
		a0 := gc_total_allocated()
		for s in 101 .. 101 + n {
			r, i := jrn_run_find(sid, tn, '', s) or { panic('find ${s}') }
			assert r.frames[i].payload.len > 0
		}
		a1 := gc_total_allocated()
		per := (a1 - a0) / u64(n)
		rows << '${n} one-frame runs: ${per} B a find'
		if per > jbr189_one_frame_max {
			fails << '${n} one-frame runs: ${per} B a find (bound ${jbr189_one_frame_max})'
		}
		journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	}
	println('JBR-189 one-frame find bytes: ${rows.join('; ')}')
	assert fails.len == 0, 'a one-frame run find: ${fails.join('; ')}'
}
