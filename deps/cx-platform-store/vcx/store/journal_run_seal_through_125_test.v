// vtest retry: 0
@[has_globals]
module store

// journal_run_seal_through_125_test.v — https://github.com/cx-home/v/issues/125 V8 (design-v125c,
// JUDGE-125 (16)): what a seal's commit holds. The foreground seal put each finished run blob
// in the staged set and held all of them until its one commit: 1,392 KB of the 2,175 KB the
// main thread allocated at the middle flush of the 768,000-record row. Each blob is now
// written through to the active log as it finishes, unsynced; the seal's commit syncs the
// log once, as before.
//   (1) a foreground seal of eight run objects (4,096 records each): the staged blob bytes'
//       high-water (red: the sum of the blobs; green: at most twice the largest), one
//       sync, and the log's bytes: every blob and the records after it as they were;
//   (2) a copy of the store directory taken after the fourth blob was put opens clean, every
//       record present, and seals to the same run objects, none twice;
//   (3) the adoption of a background seal holds no more than that either;
//   (4) the seal's reader of the log keeps its window from one seal to the next.
import code { caps_set_all, is_err_value, render_canonical }
import crypto.sha256
import cx
import cxstore
import os

const jst_tenant = 'tenant-1'
const jst_page = 1024
const jst_runs = 8
const jst_n = jst_runs * jrun_max_frames
// sha256 over the run objects' addresses, and over the log past its 16-byte header, after the
// foreground seal at 8df6e2f2 (before V8)
const jst_names = 'db2a81aa8ba9e158703f1b632b7a78e9c4c1abb058c385e58ce1e2877d50dbe2'
const jst_log = '9d12eeacf7ae9dafa069af06b1dcd645463638626c425e54c93b7ccb9cebc4f1'

__global (
	g_jst_puts = int(0)
	g_jst_high = i64(0)
	g_jst_from = string('')
	g_jst_to   = string('')
)

fn jst_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jrun_through125_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn jst_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(jst_tenant)]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jst_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { panic('close') }
}

fn jst_event(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [name "Account ${i}"] [owner "user-${i % 17}"] [amount ${(i * 37) % 10000}] [status :open]]]') or {
		panic('parse')
	}).elements[0]
}

// jst_fill — `n` records in pages, at a fixed clock (the run objects' bytes hold it)
fn jst_fill(j cx.Node, from int, n int, level string) {
	at := [cx.mk_entry('actor', cx.mk_string('service:all')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string(level))]
	opts := cx.mk_map([cx.mk_entry('clock', cx.mk_string('2026-12-15T12:00:00.000Z'))])
	for p := from; p < from + n; p += jst_page {
		mut evs := []cx.Node{cap: jst_page}
		for i in p .. p + jst_page {
			evs << jst_event(i)
		}
		r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), cx.mk_map(at), opts]) or {
			panic('append-all ${p}')
		}
		assert !is_err_value(r), 'append-all ${p}: ${render_canonical(r)}'
	}
}

fn jst_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

// jst_syncs — the active log's syncs so far
fn jst_syncs(ms &MemStore) u64 {
	_, n, _ := ms.obj_pack.active_log_stats()
	return n
}

// jst_staged — the bytes of the objects the store holds for its next commit
fn jst_staged(ms &MemStore) i64 {
	mut n := i64(0)
	for i in ms.obj_flushed .. ms.obj_sink.len() {
		n += ms.obj_sink.payload_at(i).len
	}
	return n
}

fn jst_seen(mut ms MemStore) {
	now := jst_staged(ms)
	g_jst_puts++
	if now > g_jst_high {
		g_jst_high = now
	}
	if g_jst_puts == 4 && g_jst_to != '' {
		os.cp_all(g_jst_from, g_jst_to, true) or { panic(err) }
	}
}

fn jst_watch(on bool) {
	g_jst_puts = 0
	g_jst_high = 0
	g_jrun_put_seen = voidptr(0)
	if on {
		g_jrun_put_seen = voidptr(jst_seen)
	}
}

// jst_blobs — the sealed run objects' (largest, sum) bytes, the catalog's rows checked: no
// record in two run objects and none missing
fn jst_blobs(mut ms MemStore, n int, what string) (i64, i64, []string) {
	mut big := i64(0)
	mut sum := i64(0)
	mut keys := []string{}
	mut next := 1
	for c in jrun_catalog(mut ms) or { panic(err) } {
		assert c.first_seq == next, '${what}: a run object starts at ${c.first_seq}, want ${next}'
		next += c.count
		assert c.key !in keys, '${what}: run object ${c.key} twice'
		keys << c.key
		b := store_get_blob_local(ms, c.key) or { panic(err) }
		sum += b.len
		if b.len > big {
			big = b.len
		}
	}
	assert next == n + 1, '${what}: ${next - 1} of ${n} records sealed'
	return big, sum, keys
}

// jst_entries — every entry and payload of the stream, hashed
fn jst_entries(j cx.Node, n int, what string) string {
	jj, _, _ := jrn_get_open(j)
	first, last := jrn_run_span(jj.store_id, jj.tenant, '')
	assert first == 1 && last == n, '${what}: span ${first}..${last}, want 1..${n}'
	mut h := sha256.new()
	for seq in 1 .. n + 1 {
		e := jrn_run_entry_at(jj.store_id, jj.tenant, '', seq) or { panic('${what}: no entry ${seq}') }
		p, _ := jrn_run_payload_at(jj.store_id, jj.tenant, '', seq) or {
			panic('${what}: no payload ${seq}')
		}
		h.write(render_canonical(e).bytes()) or {}
		h.write(p.bytes()) or {}
	}
	return h.sum([]u8{}).hex()
}

// ── (1) + (2) the foreground seal ───────────────────────────────────────────

fn test_a_foreground_seal_writes_each_blob_through_125() {
	root := jst_root('fg')
	g_jrun_seal_bytes = 1 << 30 // no seal but the one this case starts
	// cx-platform-store#197 P5 begins a background job at an open whose log holds runs (the
	// copy's open would); this case reads the seal it starts on this thread, so P5 is off here
	g_jrun_197_p5 = 0
	defer {
		g_jrun_197_p5 = -1
		jst_watch(false)
		g_jst_to = ''
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	src := os.join_path(root, 's')
	j := jst_open('file://${src}')
	jst_fill(j, 1, jst_n, 'full')
	mut ms := jst_ms(j)
	ms.obj_pack.leadio_settle() or { panic(err) }
	want := jst_entries(j, jst_n, 'before the seal')
	log := os.join_path(src, '.cxpack-active')
	at := jst_syncs(ms)
	g_jst_from = src
	g_jst_to = os.join_path(root, 'copy')
	jst_watch(true)
	assert store_jrun_seal(mut ms) or { panic(err) }, 'the seal sealed nothing'
	high, puts := g_jst_high, g_jst_puts
	jst_watch(false)
	syncs := jst_syncs(ms) - at
	raw := os.read_bytes(log) or { panic(err) }
	// past the header (its generation is random)
	bytes := sha256.sum256(raw[16..]).hex()
	big, sum, keys := jst_blobs(mut ms, jst_n, 'sealed')
	names := sha256.sum256(keys.join(' ').bytes()).hex()
	eprintln('seal-through 125 fg: ${puts} run objects, ${sum} bytes, largest ${big}; staged high-water ${high}; syncs ${syncs}; log ${raw.len} bytes ${bytes}; names ${names}')
	assert puts == jst_runs && keys.len == jst_runs, '${puts} run objects put, ${keys.len} listed'
	// the bytes as the seal wrote them before the cut (read on 8df6e2f2)
	assert names == jst_names, 'the run objects are not the ones the seal wrote before'
	assert bytes == jst_log, 'the log past its header is not the one the seal wrote before'
	assert jst_entries(j, jst_n, 'sealed') == want
	// (2) the copy: four blobs put, no directory record
	jc := jst_open('file://${g_jst_to}')
	assert jst_entries(jc, jst_n, 'the copy') == want, 'the copy reads other records'
	mut mc := jst_ms(jc)
	assert (jrun_catalog(mut mc) or { panic(err) }).len == 0, 'the copy names a run object before the seal committed'
	assert store_jrun_seal(mut mc) or { panic(err) }, 'the copy did not seal'
	_, _, ckeys := jst_blobs(mut mc, jst_n, 'the copy, sealed')
	assert ckeys == keys, 'the copy sealed to other run objects'
	assert jst_entries(jc, jst_n, 'the copy, sealed') == want
	jst_close(jc)
	jst_close(j)
	j2 := jst_open('file://${src}')
	assert jst_entries(j2, jst_n, 'reopened') == want
	jst_close(j2)
	assert syncs == 1, 'the seal synced the log ${syncs} times, once is its commit'
	assert high <= 2 * big, 'the seal held ${high} bytes of run objects until its commit; the largest is ${big} (${sum} in all)'
}

// the seal's syncs of the log at each durability level: as they were (red and green alike)
fn test_a_foreground_seal_syncs_as_before_125() {
	mut read := []string{}
	for level, want in {
		cxstore.Durability.full:       u64(1)
		cxstore.Durability.barrier:    u64(1)
		cxstore.Durability.background: u64(0)
		cxstore.Durability.nosync:     u64(0)
	} {
		root := jst_root('lv')
		g_jrun_seal_bytes = 1 << 30
		defer {
			g_jrun_seal_bytes = 0
			g_jrn_run_lane = false
			os.rmdir_all(root) or {}
		}
		j := jst_open('file://${root}/s')
		jst_fill(j, 1, 2 * jrun_max_frames, 'none')
		mut ms := jst_ms(j)
		ms.obj_pack.leadio_settle() or { panic(err) }
		at := jst_syncs(ms)
		store_set_flush_level(mut ms, level)
		assert store_jrun_seal(mut ms) or { panic(err) }
		store_set_flush_level(mut ms, ms.durability)
		got := jst_syncs(ms) - at
		read << '${level} ${got}'
		jst_close(j)
		assert got == want, '${level}: the seal synced the log ${got} times, want ${want}'
	}
	eprintln('seal-through 125 syncs a seal: ${read.join(', ')}')
}

// ── (3) the adoption of a background seal ───────────────────────────────────

fn test_an_adoption_writes_each_blob_through_125() {
	root := jst_root('bg')
	g_jrun_seal_bytes = 1 << 30
	defer {
		jst_watch(false)
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jst_open(url)
	jst_fill(j, 1, jst_n, 'full')
	mut ms := jst_ms(j)
	ms.obj_pack.leadio_settle() or { panic(err) }
	assert jrun_seal_bg_begin(mut ms), 'the background seal did not start'
	jrun_seal_bg_wait(ms)
	// the next page's flush adopts it: its own run record is staged beside the blobs
	at := jst_syncs(ms)
	jst_watch(true)
	jst_fill(j, jst_n + 1, jst_page, 'full')
	high, puts := g_jst_high, g_jst_puts
	jst_watch(false)
	syncs := jst_syncs(ms) - at
	big, sum, _ := jst_blobs(mut ms, jst_n, 'adopted')
	eprintln('seal-through 125 bg: ${puts} run objects, ${sum} bytes, largest ${big}; staged high-water ${high}; syncs ${syncs}; runs left ${ms.obj_pack.run_count()}')
	assert puts == jst_runs
	assert ms.obj_pack.run_count() == 1, '${ms.obj_pack.run_count()} run records left in the log, the page appended is one'
	want := jst_entries(j, jst_n + jst_page, 'adopted')
	jst_close(j)
	j2 := jst_open(url)
	assert jst_entries(j2, jst_n + jst_page, 'adopted, reopened') == want
	jst_close(j2)
	// the group-commit leader syncs its batch itself, after the lock (as before the cut): no
	// sync of the log's own count
	assert syncs == 0, 'the adoption synced the log ${syncs} times under the lock'
	assert high <= 2 * big, 'the adoption held ${high} bytes of run objects until its commit; the largest is ${big} (${sum} in all)'
}

// ── (4) the reader's window ─────────────────────────────────────────────────

fn test_the_seal_reader_keeps_its_window_125() {
	root := jst_root('rd')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jst_open('file://${root}/s')
	jst_fill(j, 1, jst_page, 'none')
	mut ms := jst_ms(j)
	ms.obj_pack.leadio_settle() or { panic(err) }
	mut be := ms.obj_pack
	mut took := []u64{}
	mut got := []string{}
	for _ in 0 .. 3 {
		a0 := gc_thread_allocated()
		mut rr := be.run_records()
		body := rr.read(0) or { panic(err) }
		n := body.len
		sum := sha256.sum256(body).hex()
		rr.close()
		took << gc_thread_allocated() - a0
		got << '${n} ${sum}'
	}
	eprintln('seal-through 125 reader: a record of ${got[0].all_before(' ')} bytes, allocated ${took}')
	assert got[1] == got[0] && got[2] == got[0]
	jst_close(j)
	$if vgc ? {
		assert took[2] < 16 * 1024, 'the third reader allocated ${took[2]} bytes: its window was made new'
	}
}
