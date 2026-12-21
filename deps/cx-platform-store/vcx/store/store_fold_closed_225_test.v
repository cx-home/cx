module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic
import time

// https://github.com/cx-home/cx-platform-store/issues/225 S2: a background fold
// worker that outlives its store's final close must not reopen the closed
// store's packs. The close releases the backend (every held pack closed); a
// worker whose merge was written commits after it, and its commit reopened the
// whole pack set (reopen_packs clears `released`) and nothing closed it again:
// each close with a fold in flight leaked one pack set — descriptors with
// CX_2037_PACKFD on, mappings with it off.
//
// The worker is held at the entry of its commit (cxstore.fold_commit_pause_arm), the store
// takes its final close, the hold is let go and the root quiesced. RED: the
// held descriptors / mapped bytes stay above their level before the open.
// GREEN: back to that level exactly, and every document reads after a reopen.

fn fc_call(name string, args []cx.Node) cx.Node {
	r := store_stdlib_builtin(name, args) or { panic('${name} returned none') }
	assert !is_err_value(r), '${name}: ${render_canonical(r)}'
	return r
}

fn fc_levels() (int, i64) {
	_, mapped := cxstore.pack_fd_counts()
	return cxstore.pack_fd_live(), mapped
}

fn fc_paused() u64 {
	p, _ := cxstore.fold_commit_pause_counts()
	return p
}

fn fc_note(line string) {
	out := os.getenv('CX225_S2_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn fc_run(packfd bool, tag string) {
	$if !(linux || macos) {
		return
	}
	caps_set_all()
	os.setenv('CX_2037_PACKFD', if packfd { '1' } else { '0' }, true)
	defer {
		os.unsetenv('CX_2037_PACKFD')
	}
	dir := os.join_path(os.temp_dir(), 'cx_fold_closed_225_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	fd0, mapped0 := fc_levels()
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if e := durability_apply(h, 'none') {
		panic('durability: ${render_canonical(e)}')
	}
	mut ms := store_for_guard(h) or { panic('no store behind the handle') }
	root := ms.root
	ms.obj_pack.set_active_seal(40)
	paused0, resumed0 := cxstore.fold_commit_pause_counts()
	cxstore.fold_commit_pause_arm()
	mut docs := []string{}
	for docs.len < 20000 && fc_paused() == paused0 {
		r := fc_call('store-put-doc-text', [h, store_str('[doc n=${docs.len} tag=${tag}]')])
		docs << sw_scalar(r)
	}
	if fc_paused() == paused0 {
		cxstore.fold_commit_pause_release()
		assert false, '${tag}: no fold worker reached its commit in ${docs.len} puts'
	}
	assert stdatomic.load_u64(&ms.fold_running) != 0, '${tag}: the held worker is running'
	// the final close, with the worker held before its commit. cx-platform-store#226 S3: the
	// last close joins a fold worker past its first write, so the hold is let go from another
	// thread 100 ms into the close (the close returns after the worker's commit)
	rel := spawn fn () {
		time.sleep(100 * time.millisecond)
		cxstore.fold_commit_pause_release()
	}()
	fc_call('store-close', [h])
	rel.wait()
	fd1, mapped1 := fc_levels()
	store_fold_quiesce_root(root)
	_, resumed := cxstore.fold_commit_pause_counts()
	assert resumed == resumed0 + 1, '${tag}: the held commit went on'
	fd2, mapped2 := fc_levels()
	line := '[225 s2] ${tag}: ${docs.len} puts; held pack descriptors ${fd0} before the open, ${fd1} after the close, ${fd2} after the orphan fold; pack bytes mapped ${mapped0} / ${mapped1} / ${mapped2}'
	eprintln(line)
	fc_note(line)
	assert fd2 == fd0 && mapped2 == mapped0, '${tag}: a fold that committed after the final close left the closed store\'s packs open: ${fd2 - fd0} descriptors, ${mapped2 - mapped0} bytes mapped over the level before the open (${line})'
	// nothing lost: every document reads after a reopen
	h2 := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	assert !is_err_value(h2), 'reopen: ${render_canonical(h2)}'
	for i, d in docs {
		g := fc_call('store-get-doc', [h2, store_str(d)])
		assert g.is_element(), '${tag}: doc ${i} lost'
	}
	fc_call('store-close', [h2])
	store_fold_quiesce_root(root)
}

fn test_a_fold_after_the_final_close_leaves_no_pack_descriptor_held() {
	fc_run(true, 'fd')
}

fn test_a_fold_after_the_final_close_leaves_no_pack_mapped() {
	fc_run(false, 'map')
}
