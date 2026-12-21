// journal_run_entry_151_test.v — cx-platform-store#151 piece P4 jrn-entry-one-pass (ADDENDUM 6
// F4, design-store151d PIECES 17:40): a laned page's entries are written ONCE — each entry's
// canonical text into the page writer's buffer, padded and hashed there, and its frame straight
// into the page's run record (the names and ts bytes a page repeats written once, the raw digest
// from the hash state) — with no second encode (JrnRunEnc.add's check, hex decode, name lookups
// and ts parse) and no re-check of the writer's own hash (jrn_run_put_page / jrn_run_page).
//   (1) golden: over a corpus of tenants, streams, actors, authorities, ts spellings, prev-hashes
//       and payloads (the store corpus' shapes, P8's int / bool spellings, #75 sync records) the
//       page's chain hashes are jrn_chain_hash's (the classic append's) and its record is
//       jrn_run_encode's over the classic values, byte for byte; each frame decodes to the
//       classic [entry] (jrn_build_entry) — and today's entry-by-entry path answers the same;
//   (2) fuzz: 100,000 random entries in pages of 1..64 (random names, ts of every shape, random
//       payload text) — the same three equalities wherever the writer answers;
//   (3) the append: append-all pages into a file:// laned store with the writer on, the same into
//       one with it off (g_jrn_run_exp 16) and into a classic store — the run records equal byte
//       for byte, every read / head equal the classic twin's and the chain verifies, after a reopen;
//   (4) old logs: a CXPKLOG5 store (classic, lane off) and a CXPKLOG6 store written entry by entry
//       reopen under the writer, take more pages, reopen again and verify, every entry as written;
//   (5) a crash at every byte of a page's commit: the store reopens with the page whole or
//       absent (never a part), the chain verifies, and a re-append lands;
//   (6) the gate: entry + frame + checks <= 8 K instructions an append on the 12,000-row's page
//       of 200 (ADDENDUM 6 F4: ~14 K today), -prod arm64; every arm64 build holds the writer at
//       60 % of today's path or less in the same run;
//   (7) retention (design-store151f JUDGED 01:38): a caller that keeps ONE answered entry of each
//       page over the 12,000 row (60 pages of 200) holds <= 1 MB of live bytes over keeping none
//       (the writer's answer shares no block across entries), printed beside today's path.
module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

@[c_extern]
fn C.thread_selfcounts(kind int, buf voidptr, n usize) int

// CX_P4_GATE_ONLY=1: case (6) alone (a timing box's build cell reads the gate, not the bytes)
const jre_gate_only = os.getenv('CX_P4_GATE_ONLY') == '1'

fn jre_instr() u64 {
	$if macos {
		mut c := [2]u64{}
		if C.thread_selfcounts(1, &c[0], usize(16)) != 0 {
			return 0
		}
		return c[0]
	} $else {
		return 0
	}
}

// jre_old — today's entry-by-entry path for a page that starts a run: the chain hashes as
// jrn_run_append_all made them (JrnRunCanon.hash, else the node lane) and the record as
// jrn_run_put_frame_locked's encoder writes it (jrn_run_enc_start + add a frame)
fn jre_old(algo string, tenant string, stream string, actor string, authority string, cur_hash string, items []JrnAllItem, pays []JrnRunPay) ?([]string, []u8) {
	mut hashes := []string{cap: items.len}
	mut prev := cur_hash
	mut cn := jrn_run_canon_start(algo, items[0].seq, tenant, stream, actor, authority,
		items[0].ts, prev, pays[0].addr)
	for i, it in items {
		mut h := cn.hash(it.seq, it.ts, prev, pays[i].addr, algo) or { '' }
		if h == '' {
			h, _ = jrn_run_hash_entry(algo, it.seq, tenant, stream, actor, authority, it.ts,
				prev, pays[i].addr)?
		}
		if !jrn_run_hash_ok(h, algo) {
			return none
		}
		hashes << h
		prev = h
	}
	mut enc := jrn_run_enc_start(tenant, stream, algo, items[0].seq, cur_hash, 1024) or {
		return none
	}
	for i, it in items {
		enc.add(actor, authority, it.ts, pays[i].canon, hashes[i]) or { return none }
	}
	return hashes, enc.buf
}

struct JrePage {
	algo      string = 'sha2-256'
	tenant    string
	stream    string
	actor     string
	authority string
	cur_hash  string
	items     []JrnAllItem
	pays      []JrnRunPay
}

// jre_check — the page's three equalities; whether the one-pass writer answered it
fn jre_check(p JrePage, what string) bool {
	// the classic chain
	mut want := []string{cap: p.items.len}
	mut prev := p.cur_hash
	for i, it in p.items {
		h := jrn_chain_hash(p.algo, it.seq, p.tenant, p.stream, p.actor, p.authority, it.ts,
			prev, p.pays[i].addr) or {
			assert false, '${what}: the classic chain hash refused entry ${i}'
			return false
		}
		want << h
		prev = h
	}
	oh, orec := jre_old(p.algo, p.tenant, p.stream, p.actor, p.authority, p.cur_hash, p.items,
		p.pays) or { return false }
	assert oh == want, '${what}: today\'s path is not the classic chain'
	// the writer takes every page the page's entry writer holds (JrnRunCanon: the default
	// algo, names the emitter spells as the node lane does, the ARMv8 step), and no other
	cs := jrn_run_canon_start(p.algo, p.items[0].seq, p.tenant, p.stream, p.actor, p.authority,
		p.items[0].ts, p.cur_hash, p.pays[0].addr)
	pg := jrn_run_page(p.algo, p.tenant, p.stream, p.actor, p.authority, p.cur_hash, p.items,
		p.pays, true) or {
		assert !cs.ok, '${what}: the one-pass writer declined a page the entry writer holds'
		return false
	}
	assert pg.hashes.len == want.len, '${what}: ${pg.hashes.len} hashes for ${want.len} entries'
	for i in 0 .. want.len {
		assert pg.hashes[i] == want[i], '${what}: entry ${i} chain hash\n  got  ${pg.hashes[i]}\n  want ${want[i]}'
	}
	assert pg.enc.buf == orec, '${what}: the record is not today\'s encoder\'s (${pg.enc.buf.len} vs ${orec.len} B)'
	assert pg.enc.count == p.items.len
	// mem:// asks hashes only
	hp := jrn_run_page(p.algo, p.tenant, p.stream, p.actor, p.authority, p.cur_hash, p.items,
		p.pays, false) or {
		assert false, '${what}: the hashes-only page refused'
		return false
	}
	assert hp.hashes == want && !hp.frames
	// the record decodes to the classic entries
	r := jrn_run_decode(pg.enc.buf) or {
		assert false, '${what}: the record does not decode: ${err}'
		return false
	}
	assert r.frames.len == p.items.len
	mut ph := p.cur_hash
	for i, it in p.items {
		got := render_canonical(jrn_run_entry(&r, i))
		exp := render_canonical(jrn_build_entry(it.seq, p.tenant, p.stream, p.actor, p.authority,
			it.ts, ph, want[i], p.pays[i].addr))
		assert got == exp, '${what}: frame ${i}\n  got  ${got}\n  want ${exp}'
		assert r.frames[i].payload == p.pays[i].canon
		ph = want[i]
	}
	// the answered [entry] values: jrn_run_entry_with's
	mut evs := []cx.Node{}
	for i in 0 .. p.items.len {
		evs << (cx.parse('[e n=${i}]') or { panic('parse') }).elements[0]
	}
	es := jrn_run_page_entries(p.tenant, p.stream, p.actor, p.authority, p.cur_hash, p.items,
		want, p.pays, evs)
	ph = p.cur_hash
	for i, it in p.items {
		w := render_canonical(jrn_run_entry_with(it.seq, p.tenant, p.stream, p.actor, p.authority,
			it.ts, ph, want[i], p.pays[i].addr, evs[i]))
		assert render_canonical(es[i]) == w, '${what}: answered entry ${i}\n  got  ${render_canonical(es[i])}\n  want ${w}'
		ph = want[i]
	}
	return true
}

fn jre_pay(src string) JrnRunPay {
	ev := (cx.parse(src) or { panic('parse ${src}') }).elements[0]
	canon, addr := jrn_run_payload(ev) or { panic('no payload: ${src}') }
	return JrnRunPay{canon, addr}
}

fn jre_events() []string {
	mut out := []string{}
	for i in 0 .. 12 {
		out << '[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [name "Account ${i}"] [owner "user-${i % 17}"] [amount ${(i * 37) % 10000}] [status :open]]]'
	}
	// P8's scalar spellings, #75 shapes, quoting
	out << ['[n 1]', '[n -0]', '[n 007]', '[b true]', '[b false]', '[x "true"]', '[x "1.50"]',
		'[r a=1 b="2" c=:k [n 3]]', '[t "a b\\"c"]', '[delta op=:update identity="q\'1" [record [id "q\'1"]]]',
		'[e]', '[u "été"]']
	return out
}

// (1)
fn test_page_golden_over_the_corpus_151() {
	if jre_gate_only {
		return
	}
	caps_set_all()
	evs := jre_events()
	mut pays := []JrnRunPay{}
	for s in evs {
		pays << jre_pay(s)
	}
	tenants := ['tenant-1', 'a b', 'ténant', 't"q']
	streams := ['', 'sync/x', 'with space']
	actors := ['service:sync0', 'user one', "o'neil", '42', 'true', '']
	auths := ['binding:t', '', 'service:sync0']
	prevs := [jrn_genesis_prev, jrn_run_payload_addr('x'), 'anchor:xyz', 'sha2-256:ABCD']
	ts_kinds := ['secs', 'ms', 'msq', 'word', 'digits', 'space', 'mixed', 'empty']
	mut answered := 0
	mut pages := 0
	mut k := 0
	for tn in tenants {
		for sm in streams {
			for ac in actors {
				for au in auths {
					k++
					for tk in ts_kinds {
						n := [1, 3, 17][k % 3]
						mut items := []JrnAllItem{}
						mut pp := []JrnRunPay{}
						for i in 0 .. n {
							seq := 5 + i
							ts := match tk {
								'secs' { jre_ts(seq) }
								'ms' { '2026-12-08T13:00:${i % 60:02}.${(i * 7) % 1000:03}Z' }
								'msq' { '2026-12-08T13:00:00.000Z' }
								'word' { 'yesterday' }
								'digits' { '${1000 + i}' }
								'space' { '2026-12-08 13:0${i % 10}' }
								'mixed' { if i % 2 == 0 { '2026-12-08T13:00:00Z' } else { 'later' } }
								else { '' }
							}
							items << JrnAllItem{
								seq: seq
								ts:  ts
							}
							pp << pays[(k + i) % pays.len]
						}
						p := JrePage{
							tenant:    tn
							stream:    sm
							actor:     ac
							authority: au
							cur_hash:  prevs[k % prevs.len]
							items:     items
							pays:      pp
						}
						pages++
						if jre_check(p, '${tn}|${sm}|${ac}|${au}|${tk}|${n}') {
							answered++
						}
					}
				}
			}
		}
	}
	println('P4 golden: ${pages} pages, ${answered} written by the one-pass writer, every one the classic chain and today\'s record')
	// the writer is the ARMv8 SHA-256 step's (elsewhere every page takes today's path)
	$if arm64 {
		assert answered * 3 >= pages * 2, 'the writer answered ${answered} of ${pages} pages'
	}
	// the row's shape is always the writer's
	mut items := []JrnAllItem{}
	mut pp := []JrnRunPay{}
	for i in 0 .. 200 {
		items << JrnAllItem{
			seq: 1 + i
			ts:  jre_ts(1 + i)
		}
		pp << pays[i % 12]
	}
	row := jre_check(JrePage{
		tenant:    'tenant-1'
		actor:     'service:all'
		authority: 'binding:t'
		cur_hash:  jrn_genesis_prev
		items:     items
		pays:      pp
	}, 'the row page')
	$if arm64 {
		assert row, 'the row page is not the writer\'s'
	}
	// another algo is never the writer's (entry by entry, as before)
	if _ := jrn_run_page('sha2-512', 'tenant-1', '', 'a', 'b', jrn_genesis_prev, items, pp,
		true)
	{
		assert false, 'sha2-512 took the one-pass writer'
	}
}

fn jre_ts(seq int) string {
	return jrn_ts_for(cx.mk_map([]cx.MapEntry{}), seq)
}

// a seeded xorshift (the fuzz is the same every run)
struct JreRng {
mut:
	s u64
}

fn (mut r JreRng) intn(n int) ?int {
	r.s ^= r.s << 13
	r.s ^= r.s >> 7
	r.s ^= r.s << 17
	return int(r.s % u64(n))
}

fn jre_rstr(mut r JreRng, pool []string) string {
	if r.intn(4) or { 0 } == 0 {
		mut b := []u8{}
		n := r.intn(12) or { 0 }
		for _ in 0 .. n {
			b << u8(32 + (r.intn(95) or { 0 }))
		}
		return b.bytestr()
	}
	return pool[r.intn(pool.len) or { 0 }]
}

// (2)
fn test_page_fuzz_100k_151() {
	if jre_gate_only {
		return
	}
	caps_set_all()
	mut r := JreRng{u64(0x151151151)}
	names := ['service:sync0', 'binding:t', 'a b', "o'n", 'x"y', '7', 'false', 'ü', '[x]', 'a=b']
	mut total := 0
	mut written := 0
	mut pages := 0
	mut wpages := 0
	for total < 100000 {
		n := 1 + (r.intn(64) or { 0 })
		tn := jre_rstr(mut r, ['tenant-1', 't 2'])
		sm := if r.intn(3) or { 0 } == 0 { '' } else { jre_rstr(mut r, ['sync/x', 's']) }
		ac := jre_rstr(mut r, names)
		au := jre_rstr(mut r, names)
		shape := r.intn(6) or { 0 }
		seq0 := 1 + (r.intn(1000000) or { 0 })
		mut items := []JrnAllItem{cap: n}
		mut pp := []JrnRunPay{cap: n}
		base := i64(r.intn(2000000000) or { 0 })
		for i in 0 .. n {
			seq := seq0 + i
			ts := match shape {
				0 { jre_ts(seq) }
				1 { jrn_run_ts_render(jrn_run_ts_ms, base * 1000 + i64(i * 13)) }
				2 { jrn_run_ts_render(jrn_run_ts_secs, base + i64(i / 3)) }
				3 { jre_rstr(mut r, ['2026-12-08T13:00:00Z', 'now', '']) }
				4 { '${base + i}' }
				else { if r.intn(8) or { 0 } == 0 { 'odd ${i}' } else { jrn_run_ts_render(jrn_run_ts_secs, base) } }
			}
			items << JrnAllItem{
				seq: seq
				ts:  ts
			}
			mut b := []u8{}
			pl := 1 + (r.intn(200) or { 0 })
			for _ in 0 .. pl {
				b << u8(32 + (r.intn(95) or { 0 }))
			}
			t := b.bytestr()
			pp << JrnRunPay{t, jrn_run_payload_addr(t)}
		}
		prev := match r.intn(3) or { 0 } {
			0 { jrn_genesis_prev }
			1 { jrn_run_payload_addr('p${seq0}') }
			else { 'anchor:${seq0}' }
		}
		ok := jre_check(JrePage{
			tenant:    tn
			stream:    sm
			actor:     ac
			authority: au
			cur_hash:  prev
			items:     items
			pays:      pp
		}, 'fuzz page ${pages} (seq ${seq0}, shape ${shape})')
		pages++
		total += n
		if ok {
			wpages++
			written += n
		}
	}
	println('P4 fuzz: ${total} entries in ${pages} pages, ${written} entries (${wpages} pages) written by the one-pass writer, every one the classic chain and today\'s record')
	$if arm64 {
		assert written * 3 >= total * 2, 'the writer wrote ${written} of ${total} entries'
	}
}

// ── the append (3), old logs (4), a crash (5) ───────────────────────────────

fn jre_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jre_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn jre_open(url string, lane bool) cx.Node {
	caps_set_all()
	g_jrn_run_lane = lane
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-1')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jre_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn jre_event(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [n ${i}] [owner "user-${i % 17}"]]]') or {
		panic('parse')
	}).elements[0]
}

// jre_page — one append-all of n events from `from` (fixed clock: two stores given the same
// calls write the same entries)
fn jre_page(j cx.Node, from int, n int, stream string, one_pass bool) string {
	mut at := [cx.mk_entry('actor', cx.mk_string('service:all')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	if stream != '' {
		at << cx.mk_entry('stream', cx.mk_string(stream))
	}
	mut evs := []cx.Node{}
	for i in from .. from + n {
		evs << jre_event(i)
	}
	opts := cx.mk_map([
		cx.mk_entry('clock', cx.mk_string('2026-12-08T22:${(from / 60) % 60:02}:${from % 60:02}Z')),
	])
	was := g_jrn_run_exp
	if !one_pass {
		g_jrn_run_exp = was | 16
	}
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), cx.mk_map(at), opts]) or {
		panic('append-all ${from}')
	}
	g_jrn_run_exp = was
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
	return render_canonical(r)
}

fn jre_read(j cx.Node, seq int, stream string) string {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(seq), cx.mk_string(stream)]) or {
		return ''
	}
	t := render_canonical(r)
	return if t == '()' { '' } else { t }
}

fn jre_head(j cx.Node, stream string) string {
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string(stream)]) or { return '' }
	return render_canonical(h)
}

fn jre_valid(j cx.Node, stream string) bool {
	v := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([
		cx.mk_entry('stream', cx.mk_string(stream)),
	])]) or { return false }
	return v.is_element() && jrn_entry_attr(v.element(), 'valid') == 'true'
}

// jre_same — every read of `stream` on `got` is `want`'s, 1..n, the heads equal, it verifies
fn jre_same(got cx.Node, want cx.Node, stream string, n int, what string) {
	for seq in 1 .. n + 1 {
		w := jre_read(want, seq, stream)
		assert w != '', '${what} ${stream}: the twin reads no seq ${seq}'
		g := jre_read(got, seq, stream)
		assert g == w, '${what} ${stream} seq ${seq}:\n  got  ${g}\n  want ${w}'
	}
	assert jre_read(got, n + 1, stream) == '', '${what} ${stream}: a read past the head'
	assert jre_head(got, stream) == jre_head(want, stream), '${what} ${stream}: the heads differ'
	assert jre_valid(got, stream), '${what} ${stream}: the chain does not verify'
}

fn jre_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

// jre_runs — the log's run records, byte for byte
fn jre_runs(j cx.Node) [][]u8 {
	ms := jre_ms(j)
	mut out := [][]u8{}
	for i in 0 .. ms.obj_pack.run_count() {
		out << ms.obj_pack.run_blob(i) or { panic(err) }
	}
	return out
}

fn jre_magic(root string) string {
	b := os.read_bytes(os.join_path(root, '.cxpack-active')) or { return '' }
	return if b.len >= 8 { b[..8].bytestr() } else { '' }
}

// (3)
fn test_append_all_writer_on_off_and_classic_equal_151() {
	if jre_gate_only {
		return
	}
	root := jre_root('eq')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	urls := ['file://${root}/on', 'file://${root}/off', 'file://${root}/classic']
	mut js := [jre_open(urls[0], true), jre_open(urls[1], true),
		jre_open(urls[2], false)]
	sizes := [1, 200, 7, 64, 3]
	mut from := 1
	mut nd := 0
	mut nx := 0
	for pi, n in sizes {
		for s in ['', 'sync/x'] {
			a0 := jre_page(js[0], from, n, s, true)
			a1 := jre_page(js[1], from, n, s, false)
			g_jrn_run_lane = false
			a2 := jre_page(js[2], from, n, s, true)
			g_jrn_run_lane = true
			assert a0 == a1, 'page ${from}: append-all answers otherwise with the writer off'
			assert a0 == a2, 'page ${from}: append-all answers otherwise than the classic store\n  got  ${a0#[..300]}\n  want ${a2#[..300]}'

			from += n
			if s == '' {
				nd += n
			} else {
				nx += n
			}
		}
		_ = pi
	}
	on := jre_runs(js[0])
	off := jre_runs(js[1])
	assert on.len > 0 && on.len == off.len, 'run records: ${on.len} with the writer, ${off.len} without'
	for i in 0 .. on.len {
		assert on[i] == off[i], 'run record ${i} differs (${on[i].len} vs ${off[i].len} B)'
	}
	for k in 0 .. 2 {
		jre_same(js[k], js[2], '', nd, 'store ${k}')
		jre_same(js[k], js[2], 'sync/x', nx, 'store ${k}')
	}
	for j in js {
		jre_close(j)
	}
	// after a reopen
	js = [jre_open(urls[0], true), jre_open(urls[1], true), jre_open(urls[2], false)]
	g_jrn_run_lane = true
	for k in 0 .. 2 {
		jre_same(js[k], js[2], '', nd, 'reopened store ${k}')
		jre_same(js[k], js[2], 'sync/x', nx, 'reopened store ${k}')
	}
	for j in js {
		jre_close(j)
	}
}

// (4)
fn test_old_logs_open_under_the_writer_151() {
	if jre_gate_only {
		return
	}
	root := jre_root('old')
	g_jrun_seal_bytes = 1 << 30
	// cx-platform-store#197 P5 begins a background job at an open whose log holds unsealed runs
	// (it seals them); this case reads the old run records byte for byte after the reopen, so
	// P5 is off here
	g_jrun_197_p5 = 0
	defer {
		g_jrun_197_p5 = -1
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	// a CXPKLOG5 store (classic) and a CXPKLOG6 one written entry by entry, and their twin
	u5 := 'file://${root}/v5'
	u6 := 'file://${root}/v6'
	ut := 'file://${root}/twin'
	j5 := jre_open(u5, false)
	jt := jre_open(ut, false)
	for p in 0 .. 3 {
		jre_page(j5, 1 + p * 20, 20, '', true)
		jre_page(jt, 1 + p * 20, 20, '', true)
	}
	jre_close(j5)
	assert jre_magic('${root}/v5') == 'CXPKLOG5', 'the classic log is ${jre_magic('${root}/v5')}'
	j6 := jre_open(u6, true)
	for p in 0 .. 3 {
		jre_page(j6, 1 + p * 20, 20, '', false)
	}
	r6 := jre_runs(j6)
	jre_close(j6)
	assert jre_magic('${root}/v6') == 'CXPKLOG6', 'the entry-by-entry log is ${jre_magic('${root}/v6')}'
	// reopened under the writer: more pages, read, reopen, verify
	for u in [u5, u6] {
		j := jre_open(u, true)
		g_jrn_run_lane = false
		for p in 3 .. 5 {
			if u == u5 {
				jre_page(jt, 1 + p * 20, 20, '', true)
			}
		}
		g_jrn_run_lane = true
		for p in 3 .. 5 {
			jre_page(j, 1 + p * 20, 20, '', true)
		}
		jre_same(j, jt, '', 100, '${u} under the writer')
		if u == u6 {
			r := jre_runs(j)
			for i in 0 .. r6.len {
				assert r[i] == r6[i], 'the old run record ${i} moved'
			}
		}
		jre_close(j)
		j2 := jre_open(u, true)
		jre_same(j2, jt, '', 100, '${u} reopened')
		jre_close(j2)
	}
	jre_close(jt)
}

// (5)
fn test_crash_at_every_byte_of_a_page_151() {
	if jre_gate_only {
		return
	}
	root := jre_root('crash')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	dir := os.join_path(root, 's')
	log := os.join_path(dir, '.cxpack-active')
	j := jre_open(url, true)
	jre_page(j, 1, 10, '', true)
	jre_page(j, 11, 10, 'sync/x', true)
	mut before := map[string]string{}
	for seq in 1 .. 11 {
		before['d${seq}'] = jre_read(j, seq, '')
	}
	for seq in 1 .. 11 {
		before['x${seq}'] = jre_read(j, seq, 'sync/x')
	}
	// the store as it stands before the page (the open store's files: its flushes are written)
	snap := os.join_path(root, 'snap')
	os.cp_all(dir, snap, true) or { panic(err) }
	b0 := os.read_bytes(log) or { panic(err) }
	jre_page(j, 21, 16, '', true)
	mut after := before.clone()
	for seq in 11 .. 27 {
		after['d${seq}'] = jre_read(j, seq, '')
	}
	full := os.read_bytes(log) or { panic(err) }
	assert full.len > b0.len && full[..b0.len] == b0, 'the page did not append to the log'
	// the crash: what the disk holds now; the live store goes (a reopen of the same
	// root in this process would share it, #628, and read its memory, not the disk)
	jre_close(j)
	mut whole := 0
	mut none_ := 0
	mut odd := ''

	for cut in b0.len .. full.len + 1 {
		os.rmdir_all(dir) or {}
		os.cp_all(snap, dir, true) or { panic(err) }
		os.write_file_array(log, full[..cut]) or { panic(err) }
		jc := jre_open(url, true)
		mut got := map[string]string{}
		for seq in 1 .. 28 {
			t := jre_read(jc, seq, '')
			if t.starts_with('[entry') {
				got['d${seq}'] = t
			} else if t != '' && odd == '' {
				odd = 'cut ${cut}: seq ${seq} reads ${t#[..200]}'
			}
		}
		for seq in 1 .. 12 {
			t := jre_read(jc, seq, 'sync/x')
			if t.starts_with('[entry') {
				got['x${seq}'] = t
			} else if t != '' && odd == '' {
				odd = 'cut ${cut}: sync/x seq ${seq} reads ${t#[..200]}'
			}
		}
		if got.len == after.len {
			for k, v in after {
				assert got[k] == v, 'cut ${cut}: ${k} reads otherwise'
			}
			whole++
		} else {
			assert got.len == before.len, 'cut ${cut} of ${b0.len}..${full.len}: ${got.len} entries (a part of the page: ${before.len} before, ${after.len} after)'
			for k, v in before {
				assert got[k] == v, 'cut ${cut}: ${k} reads otherwise'
			}
			none_++
		}
		assert jre_valid(jc, ''), 'cut ${cut}: the chain does not verify'
		if cut == b0.len || cut == full.len || cut % 53 == 0 {
			n0 := if got.len == after.len { 27 } else { 11 }
			jre_page(jc, n0, 2, '', true)
			assert jre_read(jc, n0 + 1, '') != '', 'cut ${cut}: the re-append'
			assert jre_valid(jc, ''), 'cut ${cut}: the chain after the re-append'
		}
		jre_close(jc)
	}
	if odd != '' {
		println('P4 crash: a read past the head answers no empty value (first: ${odd})')
	}
	println('P4 crash: ${full.len - b0.len + 1} cuts of a 16-entry page: ${whole} whole, ${none_} absent, none in part')
	assert whole >= 1 && none_ >= 1
}

// (6) the gate: the 12,000-row's page (zz_p9s_row_151_test.v's shape: 200 records a page, one
// actor and authority, jrn_ts_for's ts) — entry + frame + checks a record: the chain hashes, the
// run record and the answered [entry] values, min of 5 passes over 10 pages
fn test_entry_frame_checks_at_most_8k_instructions_151() {
	caps_set_all()
	$if !arm64 {
		println('P4 the gate is the ARMv8 writer\'s: not read on this machine')
		return
	}
	mut pays := []JrnRunPay{}
	for i in 0 .. 2000 {
		pays << jre_pay('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [n ${i}]]]')
	}
	mut evs := []cx.Node{}
	for i in 0 .. 200 {
		evs << jre_event(i)
	}
	mut pages := [][]JrnAllItem{}
	for p in 0 .. 10 {
		mut items := []JrnAllItem{cap: 200}
		for i in 0 .. 200 {
			seq := 1 + p * 200 + i
			items << JrnAllItem{
				seq: seq
				ts:  jre_ts(seq)
			}
		}
		pages << items
	}
	mut hs := []string{}
	for i in 0 .. 200 {
		hs << jrn_run_payload_addr('h${i}')
	}
	// a sample is one page of 200 (as an append-all of 200 writes it), each arm's min over
	// 5 passes x 10 pages — a sample that a collection lands in is not the path's cost; each
	// arm's whole passes (collections in) are printed beside it
	mut best := u64(0)
	mut obest := u64(0)
	mut nbest := u64(0)
	mut wtot := u64(0)
	mut otot := u64(0)
	for pass in 0 .. 5 {
		mut prev := jrn_genesis_prev
		mut wpass := u64(0)
		mut opass := u64(0)
		for p, items in pages {
			pp := pays[p * 200..(p + 1) * 200]
			// the writer: hashes + record, then the [entry] values
			i0 := jre_instr()
			pg := jrn_run_page('sha2-256', 'tenant-1', '', 'service:all', 'binding:t', prev,
				items, pp, true) or { panic('the row page is not the writer\'s') }
			out := jrn_run_page_entries('tenant-1', '', 'service:all', 'binding:t', prev,
				items, pg.hashes, pp, evs)
			i1 := jre_instr()
			// today's path
			oh, _ := jre_old('sha2-256', 'tenant-1', '', 'service:all', 'binding:t', prev,
				items, pp) or { panic('old') }
			mut oprev := prev
			mut oout := []cx.Node{cap: 200}
			for i, it in items {
				oout << jrn_run_entry_with(it.seq, 'tenant-1', '', 'service:all', 'binding:t',
					it.ts, oprev, oh[i], pp[i].addr, evs[i])
				oprev = oh[i]
			}
			i2 := jre_instr()
			// the writer's [entry] values alone
			nout := jrn_run_page_entries('tenant-1', '', 'service:all', 'binding:t', prev,
				items, hs, pp, evs)
			i3 := jre_instr()
			assert out.len == 200 && oout.len == 200 && nout.len == 200 && oh == pg.hashes
			if (pass == 0 && p == 0) || i1 - i0 < best {
				best = i1 - i0
			}
			if (pass == 0 && p == 0) || i2 - i1 < obest {
				obest = i2 - i1
			}
			if (pass == 0 && p == 0) || i3 - i2 < nbest {
				nbest = i3 - i2
			}
			wpass += i1 - i0
			opass += i2 - i1
			prev = pg.hashes.last()
		}
		if pass == 0 || wpass < wtot {
			wtot = wpass
		}
		if pass == 0 || opass < otot {
			otot = opass
		}
	}
	n := f64(200)
	per := f64(best) / n
	oper := f64(obest) / n
	println('P4 entry + frame + checks a row record: ${per:.0} instructions (today\'s path ${oper:.0}; the writer\'s [entry] values alone ${f64(nbest) / n:.0}); whole passes, collections in: ${f64(wtot) / 2000:.0} (today\'s ${f64(otot) / 2000:.0})')
	if best == 0 {
		println('P4 no instruction counter on this box: the gate is not read here')
		return
	}
	$if arm64 {
		assert per <= oper * 0.6, 'the writer ${per:.0} instructions a record, over 60 % of today\'s path ${oper:.0}'
	}
	$if prod && arm64 {
		assert per <= 8000.0, 'entry + frame + checks ${per:.0} instructions a record (gate 8 K; today\'s path ${oper:.0})'
	}
}


// (7)
fn jre_live() i64 {
	gc_collect()
	gc_collect()
	return i64(gc_heap_usage().total_bytes)
}

// jre_keep_one — the 12,000 row's 60 answered pages, ONE entry of each kept (or none)
fn jre_keep_one(keep bool, writer bool, pays []JrnRunPay, evs []cx.Node) ([]cx.Node, i64) {
	mut kept := []cx.Node{cap: 60}
	mut prev := jrn_genesis_prev
	for p in 0 .. 60 {
		mut items := []JrnAllItem{cap: 200}
		for i in 0 .. 200 {
			seq := 1 + p * 200 + i
			items << JrnAllItem{
				seq: seq
				ts:  jre_ts(seq)
			}
		}
		mut hs := []string{}
		mut out := []cx.Node{}
		if writer {
			pg := jrn_run_page('sha2-256', 'tenant-1', '', 'service:all', 'binding:t', prev,
				items, pays, true) or { panic('the row page is not the writer\'s') }
			hs = unsafe { pg.hashes }
			out = jrn_run_page_entries('tenant-1', '', 'service:all', 'binding:t', prev, items,
				hs, pays, evs)
		} else {
			oh, _ := jre_old('sha2-256', 'tenant-1', '', 'service:all', 'binding:t', prev, items,
				pays) or { panic('old') }
			hs = unsafe { oh }
			mut oprev := prev
			for i, it in items {
				out << jrn_run_entry_with(it.seq, 'tenant-1', '', 'service:all', 'binding:t',
					it.ts, oprev, oh[i], pays[i].addr, evs[i])
				oprev = oh[i]
			}
		}
		if keep {
			kept << out[100]
		}
		prev = hs.last()
	}
	return kept, jre_live()
}

fn test_a_kept_answer_holds_no_page_151() {
	if jre_gate_only {
		return
	}
	caps_set_all()
	mut pays := []JrnRunPay{}
	mut evs := []cx.Node{}
	for i in 0 .. 200 {
		pays << jre_pay('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [n ${i}]]]')
		evs << jre_event(i)
	}
	$if !arm64 {
		println('P4 retention: the writer is the ARMv8 step\'s — not read on this machine')
		return
	}
	mut rows := []string{}
	mut over := i64(0)
	for writer in [true, false] {
		// none, then one of each page kept (the writer's pair first, on a heap no kept
		// answer of the other arm can linger in)
		_, n0 := jre_keep_one(false, writer, pays, evs)
		kept, k0 := jre_keep_one(true, writer, pays, evs)
		assert kept.len == 60
		d := k0 - n0
		rows << '${if writer { 'writer' } else { 'today' }} ${d} B (${d / 60} B a kept entry)'
		if writer {
			over = d
		}
	}
	println('P4 retention: one answered entry of each of 60 pages kept, live bytes over none: ${rows.join('; ')}')
	assert over <= 1024 * 1024, 'a kept answer holds ${over} B over none (bound 1 MB)'
}
