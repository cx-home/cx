module store

import code { caps_set_all, caps_set_list, did_key_from_seed, is_err_value, render_canonical }
import cx
import net.http
import os
import testenv
import time

// journal_refused_read_test.v — a REFUSED durable read is answered, never read
// as an empty stream (cx-platform-connector#56 / #57; RULED design-fabric14b
// 22:54 ET 12-07 (b)). A journal on a store-serve daemon over XSP reads its
// heads over the network; with the net capability withdrawn (inside a verb
// whose effects carry no [net], or a process without the grant) the head
// alias read is DENIED (CXER0271). Before the fix jrn_refresh_head dropped
// that denial, the cache stayed at seq 0, and every reader answered EMPTY —
// connector readout calls=0, sync status cursor='' seq=0. Each read verb now
// answers the err; absence (a stream nothing committed) stays absence.

fn rr_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn rr_boot(tag string) (cx.Node, &os.Process, string) {
	salt := int((u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 400)
	cport := 41000 + 3 * salt
	xport := cport + 1
	tmp := os.join_path(os.temp_dir(), 'cx-rr-${tag}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	sseed := []u8{len: 32, init: 0x16}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_RR_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x15}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_RR_CSEED', cseed.hex(), true)
	cfg := '[cxstore-service
  [bind addr="127.0.0.1:${cport}"]
  [stores [store name="main" url="file://${tmp}/store"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_RR_SEED"]
    [policy mode=floor floor="guest"]]]'
	cfg_path := os.join_path(tmp, 'svc.cx')
	os.write_file(cfg_path, cfg) or { panic('cfg: ${err}') }
	mut proc := os.new_process('/bin/sh')
	proc.set_args(['-c',
		'exec "${testenv.cx_bin()}" store-serve --config "${cfg_path}" --exit-on-stdin-eof --allow-read --allow-write --allow-net=127.0.0.1:${cport} --allow-net=127.0.0.1:${xport} --allow-env >"${tmp}/daemon.log" 2>&1'])
	proc.set_redirect_stdio()
	proc.run()
	mut up := false
	for _ in 0 .. 100 {
		time.sleep(100 * time.millisecond)
		r0 := http.get('http://127.0.0.1:${cport}/cx-store/v1/ready') or { continue }
		if r0.status_code == 200 && r0.body.contains('[accepting true]') {
			up = true
			break
		}
	}
	if !up {
		proc.signal_kill()
		panic('rr daemon never came up: ${os.read_file(os.join_path(tmp, 'daemon.log')) or {
			''
		}}')
	}
	caps_set_all()
	idopts := cx.mk_map([
		sw_kv('xsp-did', rr_str(cdid)),
		sw_kv('xsp-seed-env', rr_str('CX_RR_CSEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [
		rr_str('cx-store+xsp://127.0.0.1:${xport}/'),
		idopts,
	]) or { panic('xsp open: ${err}') }
	if is_err_value(hx) {
		proc.signal_kill()
		panic('rr open: ${render_canonical(hx)}')
	}
	return hx, proc, tmp
}

fn rr_code(r cx.Node) string {
	if r.is_element() && r.element().name == 'err' {
		return sw_attr(r.element(), 'code')
	}
	return ''
}

fn rr_entries(r cx.Node) int {
	if r.is_element() {
		if r.element().name == 'entry' {
			return 1
		}
		mut n := 0
		for it in r.element().items {
			if it.is_element() && it.element().name == 'entry' {
				n++
			}
		}
		return n
	}
	return 0
}

fn test_a_refused_head_read_is_answered_never_an_empty_stream() {
	hx, mut proc, tmp := rr_boot('refused')
	defer {
		caps_set_all()
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	attribution := cx.mk_map([
		cx.mk_entry('actor', rr_str('did:key:rr-writer')),
		cx.mk_entry('authority', rr_str('operator')),
		cx.mk_entry('stream', rr_str('orders')),
	])
	jw := jrn_attach([hx, rr_str('tenant-17')]) or { panic('attach: ${err}') }
	assert !is_err_value(jw), 'attach: ${render_canonical(jw)}'
	for k in 0 .. 3 {
		ev := cx.mk_element(cx.Element{
			name:  'order'
			items: [cx.mk_int(i64(k))]
		})
		r := journal_stdlib_builtin('journal-append', [jw, ev, attribution]) or {
			panic('append: ${err}')
		}
		assert !is_err_value(r), 'append: ${render_canonical(r)}'
	}
	// a SECOND handle (its own cache at seq 0, as a reader in another program
	// or another verb's call holds), attached under the grant
	jr := jrn_attach([hx, rr_str('tenant-17')]) or { panic('attach 2: ${err}') }
	assert !is_err_value(jr), 'attach 2: ${render_canonical(jr)}'
	// the net capability withdrawn: every read of the stream's head is refused
	caps_set_list(['read', 'write', 'clock', 'env']) or { panic('caps: ${err}') }
	reads := {
		'journal-source':     [jr, rr_str('orders')]
		'journal-head-fresh': [jr, rr_str('orders')]
		'journal-head':       [jr, rr_str('orders')]
		'journal-since':      [jr, cx.mk_int(i64(1)), rr_str('orders')]
		'journal-slice':      [jr, cx.mk_int(i64(1)), cx.mk_int(i64(3)), rr_str('orders')]
	}
	for verb, args in reads {
		r := journal_stdlib_builtin(verb, args) or { panic('${verb}: ${err}') }
		assert rr_code(r) == 'cx-err:CXER0271', 'cx-platform-connector#56/#57: ${verb} over a served store with the alias read refused answers the refusal (CXER0271), never an empty stream: ${render_canonical(r)}'
	}
	// the grant back: the same handle reads the three committed entries
	caps_set_all()
	src := journal_stdlib_builtin('journal-source', [jr, rr_str('orders')]) or {
		panic('source: ${err}')
	}
	assert rr_entries(src) == 3, 'with the grant the same handle reads the 3 committed entries: ${render_canonical(src)}'
	// absence stays absence: a stream nothing committed is empty, not an err
	none_r := journal_stdlib_builtin('journal-source', [jr, rr_str('never-written')]) or {
		panic('source 2: ${err}')
	}
	assert rr_code(none_r) == '' && rr_entries(none_r) == 0, 'a stream nothing committed reads empty, not an err: ${render_canonical(none_r)}'
}
