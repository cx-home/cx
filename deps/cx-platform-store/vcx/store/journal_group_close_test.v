module store

import code { caps_set_all, did_key_from_seed, is_err_value, render_canonical }
import cx
import os
import testenv
import time

// journal_group_close_test.v — cx-platform-store#152: a replicated (group=)
// journal handle's close releases what its open dialed. jrn_close closed the
// store only when the handle owned it, and never the sessions the handle dialed
// to its group's voters (j.group_peers, jrn_group_session) nor the
// owed-resolution session kept beside each — so every journal:open /
// journal:close cycle of a group journal left its TCP links to the voters open
// for the life of the process (cx-platform-fabric#22: a placed fabric daemon's
// tenure loop and follower open and close a group handle per drain, +2-3
// descriptors a drain). One store-serve daemon leads group g1 alone (one
// voter: the cycle's links are the same shape on three); 20 cycles of open,
// append, close on it; the process's TCP links to the daemon's XSP port after
// the last close are back to what they were before the first open (+1 for a
// session the process keeps for reuse), never one or two more a cycle.

fn gc_tcp_links(xport int) int {
	r := os.execute('lsof -nP -a -p ${os.getpid()} -iTCP:${xport}')
	if r.exit_code != 0 {
		return 0
	}
	mut n := 0
	for l in r.output.split_into_lines() {
		if l.contains('TCP') && l.contains('ESTABLISHED') {
			n++
		}
	}
	return n
}

fn test_a_closed_group_journal_releases_its_links_to_the_voters() {
	salt := int((u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 400)
	hport := 44000 + 3 * salt
	xport := hport + 1
	tmp := os.join_path(os.temp_dir(), 'cx-gc152-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(os.join_path(tmp, 'group')) or { panic('mkdir: ${err}') }
	sseed := []u8{len: 32, init: 0x26}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_GC_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x25}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_GC_CSEED', cseed.hex(), true)
	voter := '[voter id=1 url="xsp://127.0.0.1:${xport}" did="${sdid}"]'
	cfg := '[cxstore-service
  [bind addr="127.0.0.1:${hport}"]
  [stores [store name="m" url="file://${tmp}/store"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_GC_SEED"]
    [policy mode=floor floor="guest"]
    [group name="g1" node=1 mount="m" tenant="tenant-17" dir="${tmp}/group" log-durability=barrier ${voter}]]]'
	cfg_path := os.join_path(tmp, 'svc.cx')
	os.write_file(cfg_path, cfg) or { panic('cfg: ${err}') }
	mut proc := os.new_process('/bin/sh')
	proc.set_args(['-c',
		'exec "${testenv.cx_bin()}" store-serve --config "${cfg_path}" --exit-on-stdin-eof --allow-all >"${tmp}/daemon.log" 2>&1'])
	proc.set_redirect_stdio()
	proc.run()
	defer {
		caps_set_all()
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	mut up := false
	for _ in 0 .. 150 {
		time.sleep(100 * time.millisecond)
		l := os.read_file(os.join_path(tmp, 'daemon.log')) or { '' }
		if l.contains('leads group g1 in term') {
			up = true
			break
		}
	}
	assert up, 'g1 never had a leader: ${os.read_file(os.join_path(tmp, 'daemon.log')) or { '' }}'
	caps_set_all()
	opts := cx.mk_map([
		cx.mk_entry('group', cx.mk_string('g1')),
		cx.mk_entry('group-voters', cx.mk_string('xsp://127.0.0.1:${xport}')),
		cx.mk_entry('group-read', cx.mk_string('linearizable')),
		cx.mk_entry('xsp-did', cx.mk_string(cdid)),
		cx.mk_entry('xsp-seed-env', cx.mk_string('CX_GC_CSEED')),
	])
	attribution := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:gc-writer')),
		cx.mk_entry('authority', cx.mk_string('operator')),
	])
	base := gc_tcp_links(xport)
	cycles := 20
	for k in 0 .. cycles {
		j := journal_stdlib_builtin('journal-open', [cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/m'),
			cx.mk_string('tenant-17'), opts]) or { panic('open ${k}: ${err}') }
		assert !is_err_value(j), 'open ${k}: ${render_canonical(j)}'
		r := journal_stdlib_builtin('journal-append', [j, cx.mk_element(cx.Element{
			name:  'tick'
			items: [cx.mk_int(i64(k))]
		}), attribution]) or { panic('append ${k}: ${err}') }
		assert !is_err_value(r), 'append ${k}: ${render_canonical(r)}'
		journal_stdlib_builtin('journal-close', [j]) or {}
	}
	after := gc_tcp_links(xport)
	assert after <= base + 1, 'cx-platform-store#152: ${cycles} open/append/close cycles of a group journal left ${after - base} TCP links to the voter open (${base} before, ${after} after) — a closed handle keeps what it dialed'
}
