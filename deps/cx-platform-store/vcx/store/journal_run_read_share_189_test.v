module store

// cx-platform-store#189 (DESIGN-189, the store piece of RULING design-store151v
// 06:46 (a)): a laned resolve + hydrate on file:// allocates its store share —
// everything but the event's parse — within 2,048 B an entry, so that with the
// parse at its own bound (https://github.com/cx-home/cx-core-data/issues/104,
// 1,024 B) the guard's 3 KB is met. Read at 1,200 / 12,000 / 120,000 entries
// (RULING QUAL-1). The share is the whole read (jrn_entry_node) less the parse
// of the same payloads (jrun_payload_node_raw), both read here; mem://'s whole
// read (it parses nothing) is printed beside it.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

const rs189_share_max = u64(2048)

fn rs189_event(i int) cx.Node {
	src := if i % 5 == 3 {
		'[note text="n-${i} with spaces & <marks>" [amount ${i}]]'
	} else {
		'[delta op=:create identity="r-${i}" [record [id "r-${i}"] [qty ${i * 7}]] [amount ${i}]]'
	}
	return (cx.parse(src) or { panic('parse ${src}') }).elements[0]
}

fn rs189_open(url string) cx.Node {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-189')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn rs189_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{
		name: 'x'
	}) }
}

fn rs189_journal(j cx.Node) &Journal {
	id := jrn_handle_of(j) or { panic('handle') }
	return journal_lookup(id) or { panic('journal') }
}

// rs189_read — n laned appends on `url`, then (whole read, parse alone) bytes an entry
fn rs189_read(url string, n int) (u64, u64) {
	g_jrn_run_lane = true
	j := rs189_open(url)
	for i in 1 .. n + 1 {
		at := cx.mk_map([
			cx.mk_entry('actor', cx.mk_string('service:a')),
			cx.mk_entry('authority', cx.mk_string('binding:t')),
			cx.mk_entry('durability', cx.mk_string('none')),
		])
		journal_stdlib_builtin('journal-append', [j, rs189_event(i), at]) or {
			panic('append ${i}')
		}
	}
	jj := rs189_journal(j)
	mut pays := []string{cap: n}
	for s in 1 .. n + 1 {
		f := jrun_frame_of(jj.store_id, jj.tenant, '', s) or { panic('${url}: no frame at ${s}') }
		pays << f.payload
	}
	gc_collect()
	a0 := gc_total_allocated()
	mut got := 0
	for s in 1 .. n + 1 {
		if _ := jrn_entry_node(jj, s) {
			got++
		}
	}
	a1 := gc_total_allocated()
	for p in pays {
		_ := jrun_payload_node_raw(none, p) or { panic('parse') }
	}
	a2 := gc_total_allocated()
	assert got == n, '${url}: ${got} of ${n} entries resolved'
	rs189_close(j)
	return (a1 - a0) / u64(n), (a2 - a1) / u64(n)
}

fn test_a_file_laned_read_allocates_its_store_share_within_2_kb_189() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrr_share_189_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		g_jrn_run_lane = true
	}
	mut rows := []string{}
	mut fails := []string{}
	for n in [1200, 12000, 120000] {
		fw, fp := rs189_read('file://${root}/laned-${n}', n)
		// (a mem:// read parses nothing: its frame keeps the appended node, so its whole
		// read is its store share)
		mw, _ := rs189_read('mem://jrr-share-189-${n}', n)
		fs := if fw > fp { fw - fp } else { u64(0) }
		rows << '${n}: file:// ${fw} B (parse ${fp}, store share ${fs}); mem:// ${mw} B (no parse)'
		if fs > rs189_share_max {
			fails << 'file:// at ${n} entries: the store share of a laned read is ${fs} B an entry, above ${rs189_share_max} B (whole ${fw}, parse ${fp})'
		}
	}
	println('JRR-SHARE-189 laned resolve + hydrate, B an entry: ${rows.join('; ')}')
	assert fails.len == 0, 'cx-platform-store#189: ${fails.join('; ')}'
}
