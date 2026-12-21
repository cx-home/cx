module store

// journal_run_frame_addr_33_test.v — https://github.com/cx-home/cx-platform-fabric/issues/33
// slice B1 (design-fabric33c's re-plan 1): the served pump splices each row's frame from the
// run directory and wrote its payload= by hashing the payload's text again
// (jrn_run_payload_addr, ~0.35 us a 1 KB row), while the append that made the frame had that
// address in hand. A frame an append made answers its payload address with no hash, and it is
// the address the text hashes to; a frame decoded from a run's bytes still hashes.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

fn jfa_append_all(j cx.Node, n int) {
	mut evs := []cx.Node{}
	for k in 0 .. n {
		evs << (cx.parse('[order k=${k} ${'x'.repeat(1024)}]') or { panic('parse') }).elements[0]
	}
	at := [cx.mk_entry('stream', cx.mk_string('w')), cx.mk_entry('actor', cx.mk_string('did:key:pub')),
		cx.mk_entry('authority', cx.mk_string('fabric:publish'))]
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), cx.mk_map(at)]) or {
		panic('append-all')
	}
	assert !is_err_value(r), render_canonical(r)
}

fn jfa_frames(url string, n int) []JrnRunFrame {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), render_canonical(j)
	jfa_append_all(j, n)
	jj, _, _ := jrn_get_open(j)
	mut cuts := []int{}
	return jrn_run_frames_from(jj.store_id, 'acme', 'w', 1, n, mut cuts)
}

fn test_an_appended_frame_answers_its_payload_address_with_no_hash_33() {
	g_jrn_run_lane = true
	frames := jfa_frames('mem://jfa33', 100)
	assert frames.len == 100
	h0 := g_jrn_run_addr_hash_n
	mut addrs := []string{}
	for i in 0 .. frames.len {
		addrs << frames[i].payload_addr()
	}
	hashed := g_jrn_run_addr_hash_n - h0
	assert hashed == 0, '100 appended frames hashed ${hashed} payloads for their addresses (want 0)'
	for i in 0 .. frames.len {
		assert addrs[i] == jrn_run_payload_addr(frames[i].payload), 'frame ${i}: ${addrs[i]}'
	}
}

fn test_a_decoded_frame_still_reads_its_address_from_its_text_33() {
	g_jrn_run_lane = true
	root := os.join_path(os.temp_dir(), 'cx_jfa33_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	frames := jfa_frames('file://${root}/s', 20)
	assert frames.len == 20
	for i in 0 .. frames.len {
		assert frames[i].payload_addr() == jrn_run_payload_addr(frames[i].payload)
	}
}
