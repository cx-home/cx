module store

import os
import time
import code { caps_set_all }
import cx
import sync.stdatomic

// cx-private#2037 P28X slice M4 (design-private2037w RULING 07:17 ET 12-05):
// with CX_2037_SEALNOW=1 a due seal no longer waits for an in-flight
// checkpoint job — the leader rotates the log at its threshold, the seal's
// worker writes the segment, and the seal's manifest (and log-riding
// sidecar) append is queued behind the job's adoption. Before, the log kept
// filling while a job ran (store_cxpack.v: a due seal held while ms.ckpt_job)
// and sealed at up to ~2x its threshold: W2's max RSS spikes (the collector
// heap at the deferred big seals).
//
// RED (switch off, or a build without it): the first seal after a held job
// carries > 1.5x the threshold's objects. GREEN: every seal <= 1.1x.
// DURABILITY in the same run: a kill (i) between the seal's rotation and
// the job's adoption and (ii) between the adoption and the queued manifest
// append reopens every root, alias and lineage act (counted), trusted.

const sn_thr = 40

fn sn_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn sn_ms(n cx.Node) &MemStore {
	id := store_handle_of(n) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn sn_put(h cx.Node, text string) string {
	r := sn_call('store-put-doc-text', [h, store_str(text)])
	if r.is_scalar_node() {
		return cx.scalar_value_str_public(r.scalar_node().value)
	}
	panic('put did not return a hash: ${r}')
}

struct SnSnap {
	dir     string
	boot    string
	acts    int
	roots   int
	aliases int
	head    i64
	docs    []string
	tags    map[string]string
}

fn sn_snap(ms &MemStore, dir string, docs []string, tags map[string]string) SnSnap {
	return SnSnap{
		dir:     dir
		boot:    ms.feed_boot
		acts:    store_adv_len(ms)
		roots:   store_root_count(ms)
		aliases: store_alias_count(ms)
		head:    store_adv_head(ms, 'docs')
		docs:    docs.clone()
		tags:    tags.clone()
	}
}

// sn_reopen_check — the copy at a kill point reopens with every root, alias
// and lineage act it had (the lineage trusted: same boot, same acts)
fn sn_reopen_check(s SnSnap, what string) {
	h2 := store_open_impl('file://${s.dir}', '', '', false, true, map[string]string{})
	ms2 := sn_ms(h2)
	eprintln('[p28x sealnow] ${what}: roots ${s.roots}/${store_root_count(ms2)} aliases ${s.aliases}/${store_alias_count(ms2)} acts ${s.acts}/${store_adv_len(ms2)} boot-same=${ms2.feed_boot == s.boot}')
	assert store_root_count(ms2) == s.roots, '${what}: roots ${store_root_count(ms2)} of ${s.roots}'
	assert store_alias_count(ms2) == s.aliases, '${what}: aliases ${store_alias_count(ms2)} of ${s.aliases}'
	assert ms2.feed_boot == s.boot, '${what}: the lineage reopened untrusted (a new boot)'
	assert store_adv_len(ms2) == s.acts, '${what}: lineage acts ${store_adv_len(ms2)} of ${s.acts}'
	assert store_adv_head(ms2, 'docs') == s.head, '${what}: docs head'
	for i, d in s.docs {
		assert (store_root(ms2, d) or { []u8{} }).len > 0, '${what}: doc ${i}'
	}
	for k, v in s.tags {
		assert (store_alias(ms2, k) or { '' }) == v, '${what}: alias ${k}'
	}
	sn_call('store-close', [h2])
}

struct SnSeals {
mut:
	seen  voidptr
	worst int
	sum   int // objects of the seals noted
}

// sn_note — a seal begun since the last call: its objects over the threshold
fn sn_note(ms &MemStore, mut sw SnSeals) {
	if ms.seal_job != unsafe { nil } && voidptr(ms.seal_job) != sw.seen {
		sw.seen = voidptr(ms.seal_job)
		objs := ms.seal_job.spec.idx.len()
		sw.sum += objs
		r := objs * 100 / sn_thr
		eprintln('[p28x sealnow] seal objs=${objs} thr=${sn_thr} x${f64(r) / 100.0} ckpt-in-flight=${ms.ckpt_job != unsafe { nil }}')
		if r > sw.worst {
			sw.worst = r
		}
	}
}

// sn_run — one run: a checkpoint job held in flight across `hold` puts, then
// released; answers the largest seal's objects over the threshold (x100)
fn sn_run(sealnow bool, leadio bool, tag string) int {
	caps_set_all()
	os.setenv('CX_2037_SEALNOW', if sealnow { '1' } else { '0' }, true)
	os.setenv('CX_2037_LEADIO', if leadio { '1' } else { '0' }, true)
	defer {
		os.unsetenv('CX_2037_SEALNOW')
		os.unsetenv('CX_2037_LEADIO')
	}
	dir := os.join_path(os.temp_dir(), 'cx_sealnow_${tag}_${os.getpid()}')
	k1 := dir + '-k1'
	k2 := dir + '-k2'
	for d in [dir, k1, k2] {
		os.rmdir_all(d) or {}
	}
	defer {
		for d in [dir, k1, k2] {
			os.rmdir_all(d) or {}
		}
	}
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	mut ms := sn_ms(h)
	ms.refs_floor = 12
	ms.bg_ckpt = true
	ms.obj_pack.set_active_seal(sn_thr)
	mut docs := []string{}
	mut tags := map[string]string{}
	mut n := 0
	for n < 20 {
		docs << sn_put(h, '[doc n=${n}]')
		n++
	}
	store_ckpt_join(mut ms)
	store_seal_join(mut ms) or { panic(err) }
	// a checkpoint starts; its worker finishes and is held in flight (its
	// done flag read back to 0: nothing adopted, as for a long job)
	for ms.ckpt_job == unsafe { nil } && n < 200 {
		docs << sn_put(h, '[doc n=${n}]')
		n++
	}
	assert ms.ckpt_job != unsafe { nil }, 'a background checkpoint started'
	mut job := ms.ckpt_job
	for stdatomic.load_u64(&job.done) == 0 {
		time.sleep(200 * time.microsecond)
	}
	stdatomic.store_u64(&job.done, 0)
	// the seals from here on: their objects over the threshold
	mut sw := SnSeals{
		seen: voidptr(ms.seal_job)
	}
	// every seal from here on counts (store_seal_count): one the leader's
	// flush begins and joins in the same turn is not seen between puts
	g_seal_n = 0
	g_seal_objs_max = 0
	// the held job spans 1.67x the threshold's objects written (the log's
	// own and every seal's since the hold): an alias every 4th put
	for i in 0 .. 400 {
		d := sn_put(h, '[doc n=${n}]')
		docs << d
		n++
		if i % 4 == 0 {
			sn_call('store-set-alias', [h, store_str('tag/${i}'), store_str(d)])
			tags['tag/${i}'] = d
		}
		sn_note(ms, mut sw)
		if ms.obj_pack.active_count() + sw.sum >= 5 * sn_thr / 3 {
			break
		}
	}
	assert ms.ckpt_job != unsafe { nil } && voidptr(ms.ckpt_job) == voidptr(job), 'the job is still in flight'
	if sealnow {
		assert ms.seal_job != unsafe { nil }, 'a due seal rotated beside the job in flight'
	}
	if ms.seal_job != unsafe { nil } {
		for stdatomic.load_u64(&ms.seal_job.done) == 0 {
			time.sleep(200 * time.microsecond)
		}
	}
	// kill (i): the seal rotated, the job not adopted
	store_ckpt_sweep_wait(ms) // cx-private#2037 P32X: an adopt's file sweep runs on its own thread
	os.cp_all(dir, k1, true) or { panic('copy: ${err.msg()}') }
	s1 := sn_snap(ms, k1, docs, tags)
	// the job is adopted (no flush: the queued manifest append not yet made)
	stdatomic.store_u64(&job.done, 1)
	store_ckpt_poll(mut ms)
	assert ms.ckpt_job == unsafe { nil }
	if sealnow {
		assert ms.seal_job != unsafe { nil }, 'the seal waits for its manifest append'
	}
	// kill (ii): the job adopted, the seal's manifest append still queued
	store_ckpt_sweep_wait(ms) // cx-private#2037 P32X: an adopt's file sweep runs on its own thread
	os.cp_all(dir, k2, true) or { panic('copy: ${err.msg()}') }
	s2 := sn_snap(ms, k2, docs, tags)
	// the writes go on: the next seal after the release
	for i in 0 .. 3 * sn_thr {
		docs << sn_put(h, '[doc n=${n}]')
		n++
		if i % 5 == 0 {
			sn_call('store-set-alias', [h, store_str('late/${i}'), store_str(docs.last())])
			tags['late/${i}'] = docs.last()
		}
		sn_note(ms, mut sw)
	}
	store_ckpt_join(mut ms)
	store_seal_join(mut ms) or { panic(err) }
	s3 := sn_snap(ms, dir, docs, tags)
	worst := g_seal_objs_max * 100 / sn_thr
	eprintln('[p28x sealnow] ${tag}: seals ${g_seal_n} since the hold, the largest ${g_seal_objs_max} objects (x${f64(worst) / 100.0} of ${sn_thr})')
	sn_call('store-close', [h])
	sn_reopen_check(s1, '${tag} kill (i) rotate..adopt')
	sn_reopen_check(s2, '${tag} kill (ii) adopt..manifest append')
	sn_reopen_check(s3, '${tag} after the joins')
	return worst
}

fn test_a_due_seal_does_not_wait_for_the_checkpoint_in_flight() {
	for leadio in [false, true] {
		w := sn_run(true, leadio, if leadio { 'on-ul' } else { 'on' })
		eprintln('[p28x sealnow] SEALNOW=1 LEADIO=${leadio}: largest seal x${f64(w) / 100.0} of the threshold')
		assert w <= 110, 'a seal carried x${f64(w) / 100.0} of its threshold (bar <= 1.1x) while a checkpoint ran'
	}
}

fn test_the_switch_off_keeps_the_deferred_seal_and_reopens_whole() {
	w := sn_run(false, false, 'off')
	eprintln('[p28x sealnow] SEALNOW=0: largest seal x${f64(w) / 100.0} of the threshold')
	assert w > 150, 'off: the seal is held behind the job (x${f64(w) / 100.0})'
}

// design-private2037x 08:15: the switch-OFF shape of the kill the fix
// covers — a checkpoint adopts on the active log (its sidecar's `W` record
// names a prefix of the log's lineage records), then that log's seal is cut
// short after the rotation (no sidecar or manifest append yet). The open
// that finishes the seal appended the whole log's lineage records, the
// prefix twice: the lineage reopened untrusted (a reseed under a new boot).
fn test_a_seal_cut_short_after_a_checkpoint_on_its_log_reopens_a_trusted_lineage() {
	caps_set_all()
	os.unsetenv('CX_2037_SEALNOW')
	dir := os.join_path(os.temp_dir(), 'cx_sealnow_offcut_${os.getpid()}')
	k := dir + '-k'
	for d in [dir, k] {
		os.rmdir_all(d) or {}
	}
	defer {
		for d in [dir, k] {
			os.rmdir_all(d) or {}
		}
	}
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	mut ms := sn_ms(h)
	ms.refs_floor = 12
	ms.bg_ckpt = true
	ms.obj_pack.set_active_seal(1000) // no seal on its own: the test drives it
	mut docs := []string{}
	mut n := 0
	for n < 20 {
		docs << sn_put(h, '[doc n=${n}]')
		n++
	}
	store_ckpt_join(mut ms)
	store_seal_join(mut ms) or { panic(err) }
	for ms.ckpt_job == unsafe { nil } && n < 200 {
		docs << sn_put(h, '[doc n=${n}]')
		n++
	}
	assert ms.ckpt_job != unsafe { nil }, 'a background checkpoint started'
	store_ckpt_join(mut ms)
	// acts after the adoption ride the same log past the sidecar's W record
	for i in 0 .. 6 {
		d := sn_put(h, '[doc n=${n}]')
		docs << d
		n++
		sn_call('store-set-alias', [h, store_str('t/${i}'), store_str(d)])
	}
	_, gen, _ := ms.obj_pack.active_lin_state()
	side := os.join_path(dir, store_lineage_name)
	side_text := os.read_file(side) or { panic('sidecar') }
	assert side_text.contains('\nW\t${gen:016x}\t'), 'the checkpoint sidecar names a prefix of the active log (gen ${gen:016x})'
	// the seal is cut short after its rotation: a kill there
	spec := ms.obj_pack.seal_rotate() or { panic(err) }
	store_ckpt_sweep_wait(ms) // cx-private#2037 P32X: an adopt's file sweep runs on its own thread
	os.cp_all(dir, k, true) or { panic('copy: ${err.msg()}') }
	s := sn_snap(ms, k, docs, map[string]string{})
	// the original finishes its seal by hand
	mut job := &SealJob{
		spec: spec
		mp:   os.join_path(dir, cxpack_manifest)
		side: side
	}
	store_seal_work(mut job) or { panic(err) }
	ms.obj_pack.seal_adopt(spec) or { panic(err) }
	sn_call('store-close', [h])
	sn_reopen_check(s, 'switch off: a seal cut short after a checkpoint on its log')
}
