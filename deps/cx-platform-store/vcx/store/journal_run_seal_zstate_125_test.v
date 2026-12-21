// vtest retry: 0
module store

// journal_run_seal_zstate_125_test.v — https://github.com/cx-home/v/issues/125 V7 (design-v125c,
// JUDGE-125 (15) and (16)): the compressor state of a seal (miniz's tdefl, 319,352 bytes of
// the C heap) was made at each seal and freed at its end. It is kept for the next seal, at
// most jrun_z_keep of them.
//   (1) fourteen seals, background and foreground by turns: the states made (red: one a
//       seal, 14; green: at most 2), every record as appended after a reopen;
//   (2) blobs made by many threads at once over the kept states: each the bytes a first
//       state writes, each reads back, and no more than jrun_z_keep states kept after.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

const jz_tenant = 'tenant-1'
const jz_page = 200

fn jz_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(jz_tenant)]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jz_page_add(j cx.Node, from int) {
	at := [cx.mk_entry('actor', cx.mk_string('service:all')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	mut evs := []cx.Node{cap: jz_page}
	for i in from .. from + jz_page {
		evs << (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [name "Account ${i}"] [amount ${(i * 37) % 10000}]]]') or {
			panic('parse')
		}).elements[0]
	}
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), cx.mk_map(at)]) or {
		panic('append-all ${from}')
	}
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
}

fn jz_read(j cx.Node, n int) []string {
	jj, _, _ := jrn_get_open(j)
	first, last := jrn_run_span(jj.store_id, jj.tenant, '')
	assert first == 1 && last == n, 'span ${first}..${last}, want 1..${n}'
	mut out := []string{cap: n}
	for seq in 1 .. n + 1 {
		p, _ := jrn_run_payload_at(jj.store_id, jj.tenant, '', seq) or { panic('no payload ${seq}') }
		out << p
	}
	return out
}

fn test_fourteen_seals_make_at_most_two_compressor_states_125() {
	root := os.join_path(os.temp_dir(), 'cx_jrun_zstate125_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_jrun_seal_bytes = 1 << 30 // no seal but the ones this case starts
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jz_open(url)
	jj, _, _ := jrn_get_open(j)
	mut ms := store_lookup(jj.store_id) or { panic('store') }
	made0 := g_jrun_z_made
	for k in 0 .. 14 {
		jz_page_add(j, 1 + k * jz_page)
		ms.obj_pack.leadio_settle() or { panic(err) }
		if k % 2 == 0 {
			assert jrun_seal_bg_begin(mut ms), 'background seal ${k} did not start'
			assert jrun_seal_bg_join(mut ms) or { panic(err) }, 'background seal ${k} was not adopted'
		} else {
			assert store_jrun_seal(mut ms) or { panic(err) }, 'seal ${k} sealed nothing'
		}
	}
	made := g_jrun_z_made - made0
	eprintln('seal-zstate 125: 14 seals, ${made} compressor states made')
	want := jz_read(j, 14 * jz_page)
	jz_close(j)
	j2 := jz_open(url)
	assert jz_read(j2, 14 * jz_page) == want
	jz_close(j2)
	assert made <= 2, '${made} compressor states made over 14 seals'
}

fn jz_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { panic('close') }
}

fn jz_body(k int) []u8 {
	mut b := []u8{}
	for i in 0 .. 3000 {
		b << 'frame ${k} ${i} ${(i * 7919 + k) % 10007};'.bytes()
	}
	return b
}

fn jz_encode(k int, rounds int) bool {
	body := jz_body(k)
	first := jrun_blob_encode(body)
	for _ in 0 .. rounds {
		b := jrun_blob_encode(body)
		if b != first || (jrun_blob_decode(b) or { return false }) != body {
			return false
		}
	}
	return true
}

fn test_many_threads_share_the_kept_states_125() {
	alone := jrun_blob_encode(jz_body(3))
	mut ths := []thread bool{}
	for k in 0 .. 8 {
		ths << spawn jz_encode(k, 40)
	}
	for k, ok in ths.wait() {
		assert ok, 'thread ${k}: a blob differs, or does not read back'
	}
	assert jrun_blob_encode(jz_body(3)) == alone
	assert g_jrun_z_nidle <= jrun_z_keep, '${g_jrun_z_nidle} states kept'
}
