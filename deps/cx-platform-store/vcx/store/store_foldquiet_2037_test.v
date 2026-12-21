module store

import os
import time
import code { caps_set_all }
import cx
import sync.stdatomic

// cx-private#2037 P28X slice M5 step (B) (CX_2037_FOLDLEAN=1): a segment
// fold that would begin within one heartbeat (the store's
// flush_interval_ms) after a checkpoint adopt or freeze waits that
// heartbeat out — W2's max RSS rode on the post-adopt burst (adopt + the
// next freeze + seg-folds stacked on them, 0.75 KB an object each).
//
// A checkpoint job is held in flight (its done flag read back to 0, as for
// a long job) while writes seal segments, then released and adopted; the
// writes go on at once, so their seals' folds come due right after the
// adopt. RED (switch off): folds begin inside the window (g_fold_in_window
// > 0). GREEN: none begins inside it, and folds still run after it (the
// segments are folded by the end, nothing lost).

const fq_thr = 40

// the heartbeat of the test's store: long enough that the writes after the
// adopt seal and come due inside it on any box
const fq_beat_ms = 4000

fn fq_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn fq_ms(n cx.Node) &MemStore {
	id := store_handle_of(n) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn fq_put(h cx.Node, text string) string {
	r := fq_call('store-put-doc-text', [h, store_str(text)])
	if r.is_scalar_node() {
		return cx.scalar_value_str_public(r.scalar_node().value)
	}
	panic('put did not return a hash: ${r}')
}

struct FqRun {
	in_window u64
	begun     u64
	segs_end  int
	docs      int
}

fn fq_run(lean bool, tag string) FqRun {
	caps_set_all()
	os.setenv('CX_2037_FOLDLEAN', if lean { '1' } else { '0' }, true)
	defer {
		os.unsetenv('CX_2037_FOLDLEAN')
	}
	dir := os.join_path(os.temp_dir(), 'cx_foldquiet_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	mut ms := fq_ms(h)
	ms.refs_floor = 12
	ms.bg_ckpt = true
	ms.flush_interval_ms = fq_beat_ms
	ms.obj_pack.set_active_seal(fq_thr)
	mut docs := []string{}
	mut n := 0
	for n < 20 {
		docs << fq_put(h, '[doc n=${n}]')
		n++
	}
	store_ckpt_join(mut ms)
	store_seal_join(mut ms) or { panic(err) }
	// a checkpoint starts; its worker finishes and is held in flight
	for ms.ckpt_job == unsafe { nil } && n < 200 {
		docs << fq_put(h, '[doc n=${n}]')
		n++
	}
	assert ms.ckpt_job != unsafe { nil }, 'a background checkpoint started'
	mut job := ms.ckpt_job
	for stdatomic.load_u64(&job.done) == 0 {
		time.sleep(200 * time.microsecond)
	}
	stdatomic.store_u64(&job.done, 0)
	// past the freeze's heartbeat: the writes while the job is held seal
	// segments and fold them as the base does
	time.sleep((fq_beat_ms + 100) * time.millisecond)
	for _ in 0 .. 6 * fq_thr {
		docs << fq_put(h, '[doc n=${n}]')
		n++
	}
	for stdatomic.load_u64(&ms.fold_running) != 0 {
		time.sleep(time.millisecond)
	}
	assert ms.ckpt_job != unsafe { nil } && voidptr(ms.ckpt_job) == voidptr(job), 'the job is still in flight'
	// from here: the adopt, and the writes right after it
	g_fold_begun = 0
	g_fold_in_window = 0
	stdatomic.store_u64(&job.done, 1)
	store_ckpt_poll(mut ms)
	assert ms.ckpt_job == unsafe { nil }, 'the job was adopted'
	t_adopt := time.now()
	for _ in 0 .. 3 * fq_thr {
		docs << fq_put(h, '[doc n=${n}]')
		n++
	}
	el := time.since(t_adopt).milliseconds()
	eprintln('[p28x foldquiet] ${tag}: ${3 * fq_thr} puts in ${el} ms after the adopt (heartbeat ${fq_beat_ms} ms); folds begun so far ${g_fold_begun}, in the window ${g_fold_in_window}')
	// past the heartbeat: the folds run (the deferred ones and any later)
	time.sleep((fq_beat_ms + 200) * time.millisecond)
	for _ in 0 .. 2 * fq_thr {
		docs << fq_put(h, '[doc n=${n}]')
		n++
	}
	for stdatomic.load_u64(&ms.fold_running) != 0 {
		time.sleep(time.millisecond)
	}
	store_ckpt_join(mut ms)
	store_seal_join(mut ms) or { panic(err) }
	// the last adopt's heartbeat out, then one write: its flush kicks the
	// folds still due
	time.sleep((fq_beat_ms + 100) * time.millisecond)
	docs << fq_put(h, '[doc n=${n}]')
	n++
	for stdatomic.load_u64(&ms.fold_running) != 0 {
		time.sleep(time.millisecond)
	}
	r := FqRun{
		in_window: g_fold_in_window
		begun:     g_fold_begun
		segs_end:  ms.obj_pack.live_segments()
		docs:      docs.len
	}
	eprintln('[p28x foldquiet] ${tag}: folds begun ${r.begun} since the adopt, ${r.in_window} inside its heartbeat; live segments at the end ${r.segs_end}')
	fq_call('store-close', [h])
	// every document reads back after a reopen
	h2 := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	ms2 := fq_ms(h2)
	for i, d in docs {
		assert (store_root(ms2, d) or { []u8{} }).len > 0, '${tag}: doc ${i} lost'
	}
	fq_call('store-close', [h2])
	return r
}

fn test_a_fold_does_not_begin_within_a_heartbeat_of_a_checkpoint_adopt() {
	off := fq_run(false, 'off')
	eprintln('[p28x foldquiet] FOLDLEAN=0: ${off.in_window} of ${off.begun} folds began inside the post-adopt heartbeat')
	on := fq_run(true, 'on')
	eprintln('[p28x foldquiet] FOLDLEAN=1: ${on.in_window} of ${on.begun} folds began inside the post-adopt heartbeat')
	assert off.in_window > 0, 'the switch-off run no longer stacks a fold on the adopt (the test reads nothing)'
	assert on.in_window == 0, '${on.in_window} folds began inside the heartbeat after the adopt (bar 0)'
	assert on.begun > 0, 'no fold ran after the heartbeat: the deferral starved the folds'
	assert on.segs_end <= off.segs_end + 1, 'segments left unfolded: ${on.segs_end} vs ${off.segs_end}'
}
