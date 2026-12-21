module store

// store_advert_size_test.v — cx-platform-store#27 (STORE27-1): the signed
// [store-advert] an attach sends does not grow with the journal. A journal
// advances one alias per entry; the head set names the aliases plane as one
// stream, so the advert's bytes and the time to build and sign it at attach
// are the same at any entry count.
import code { caps_set_all, is_err_value }
import cx
import os
import time

fn ad_append(j cx.Node, i int) {
	ev := cx.mk_element(cx.Element{
		name:  'amount'
		items: [cx.mk_int(i64(i))]
	})
	attribution := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:ad-writer')),
		cx.mk_entry('authority', cx.mk_string('operator')),
		cx.mk_entry('durability', cx.mk_string('none')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, attribution]) or { panic('append') }
	assert !is_err_value(r), 'append ${i} refused'
}

// the attach's advert step: the head set under the store lock, then the
// signature (sx_send_advert); its text and the time it took
fn ad_advert(h cx.Node, seed []u8) (string, i64) {
	t0 := time.sys_mono_now()
	hs := sx_advert_head_set(h, true) or { panic('head set') }
	adv := sx_advert_text(hs, 0, seed, 'did:key:ad-daemon') or { panic('sign') }
	return adv, i64(time.sys_mono_now() - t0)
}

fn ad_store(tag string) (string, cx.Node, cx.Node) {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_ad_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	j := journal_stdlib_builtin('journal-attach', [h, store_str('ledger')]) or { panic('attach') }
	assert !is_err_value(j), 'journal-attach refused'
	return root, h, j
}

fn test_the_advert_does_not_grow_with_the_journal() {
	root, h, j := ad_store('small')
	defer {
		os.rmdir_all(root) or {}
	}
	seed := []u8{len: 32, init: u8(index + 1)}
	for i in 0 .. 20 {
		ad_append(j, i)
	}
	a20, _ := ad_advert(h, seed)
	for i in 20 .. 400 {
		ad_append(j, i)
	}
	a400, _ := ad_advert(h, seed)
	assert a20.count('plane="aliases"') == 1, 'one aliases entry: ${a20}'
	assert a400.count('[s ') == a20.count('[s '), 'the head set names the same streams at 20 and 400 entries'
	// the signature and the positions' digits are all that differ
	assert a400.len - a20.len <= 6, 'the advert does not grow: ${a20.len} -> ${a400.len} bytes'
}

// the measured row (the issue's acceptance): advert bytes and the advert's
// build-and-sign time at each entry count in CX_ADVERT_COUNTS (the row:
// 10000,100000,1000000), median of 5 at each; off by default. Lines go to
// CX_ADVERT_OUT (a passing V test's output is not shown).
fn test_the_advert_row() {
	counts := os.getenv('CX_ADVERT_COUNTS')
	if counts == '' {
		return
	}
	out := os.getenv('CX_ADVERT_OUT')
	root, h, j := ad_store('row')
	defer {
		os.rmdir_all(root) or {}
	}
	seed := []u8{len: 32, init: u8(index + 1)}
	mut n := 0
	for c in counts.split(',') {
		target := c.int()
		for n < target {
			ad_append(j, n)
			n++
		}
		mut times := []i64{}
		mut bytes := 0
		for _ in 0 .. 5 {
			adv, ns := ad_advert(h, seed)
			bytes = adv.len
			times << ns
		}
		times.sort()
		line := '[advert entries=${n} bytes=${bytes} build-sign-us=${times[2] / 1000} min-us=${times[0] / 1000} max-us=${times[4] / 1000}]\n'
		if out != '' {
			mut f := os.open_append(out) or { panic('CX_ADVERT_OUT: ${err}') }
			f.write_string(line) or {}
			f.close()
		}
	}
}
