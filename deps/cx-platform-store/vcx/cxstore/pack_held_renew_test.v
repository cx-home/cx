module cxstore

import os

// cx-platform-store#58 (store.md §10.1 Resident memory): a held-open pack's
// mapping is renewed at each new segment and each fold, so the footer pages
// the put path's dedup probes fault in do not stay in the process's resident
// set. After cx-platform-reference#22's 1,000,000-document load the daemon's
// held packs kept 83 MB of footer pages resident (of 183 MB).

fn held_renew_rss_kb() int {
	return os.execute('ps -o rss= -p ${os.getpid()}').output.trim_space().int()
}

fn held_renew_dir(name string) string {
	d := os.join_path(os.temp_dir(), 'cxstore_held_renew_${os.getpid()}_${name}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn test_held_packs_keep_no_probed_footer_pages_resident() {
	$if !(linux || macos) {
		return
	}
	dir := held_renew_dir('footers')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	pad := []u8{len: 220, init: u8(`x`)}
	// 400,000 objects over 40 segments, folded as a store folds them: the held
	// packs' footer indexes are 44 bytes an object, ~17 MB
	for s in 0 .. 40 {
		for i in 0 .. 10000 {
			mut p := 'seg-${s}-obj-${i}-'.bytes()
			p << pad
			b.put_object(p) or { panic(err) }
		}
		b.flush_segment() or { panic(err) }
		b.fold_drain() or { panic(err) }
	}
	mut footers := 0
	for r in b.packs {
		footers += int(r.rd.count) * 44
	}
	assert footers >= 400000 * 44
	// what the held packs keep resident: the drop when each is mapped afresh
	before := held_renew_rss_kb()
	for h in b.packs {
		h.rd.renew(h.path)
	}
	dropped := before - held_renew_rss_kb()
	assert dropped * 1024 < footers / 4, 'the held packs kept ${dropped} KB resident beyond a fresh mapping (their footers: ${footers / 1024} KB)'
	// the renewed mappings answer as before
	mut want := 'seg-3-obj-7-'.bytes()
	want << pad
	assert b.packs_have(object_name(want))
	mut r := open_pack_object_backend(dir)
	got := r.load_objects() or { panic(err) }
	assert got.len == 400000
	assert got[object_name(want).hex()] == want
}
