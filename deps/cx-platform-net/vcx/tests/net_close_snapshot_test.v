module main

import os
import testenv
import net

// cx-core-code#377 stage 2: a closed handle keeps no record in the process, so what net.md
// keeps readable after close comes from the handle VALUE. §3: "Both local-addr and
// remote-addr are allowed after close — they return the cached snapshot taken at
// connect/bind time"; §2.5: is-eof is true on a closed handle; is-open is false. Read
// through the real prims, on a dialed socket and a listener: after close each answers
// what it answered while open. (An accepted socket records no address yet —
// https://github.com/cx-home/cx-platform-net/issues/34.)

// snap_section answers the text between `[name` and the `] [next` that follows it.
fn snap_section(out string, name string, next string) string {
	return out.all_after('[${name}').all_before('] [${next}')
}

fn test_a_closed_socket_and_listener_answer_their_address_snapshot() {
	mut peer := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	defer {
		peer.close() or {}
	}
	pport := peer.addr() or { panic(err) }.port() or { panic(err) }
	prog := os.join_path(os.temp_dir(), 'cx_net_close_snapshot_${os.getpid()}.cx')
	os.write_file(prog, '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$l [\$net:listen-tcp "tcp://127.0.0.1:0" {}]]\n' +
		'      [= \$s [\$net:dial-tcp "tcp://127.0.0.1:${pport}" {}]]\n' +
		'      [= \$lb [\$net:local-addr \$s]]\n' + '      [= \$rb [\$net:remote-addr \$s]]\n' +
		'      [= \$llb [\$net:local-addr \$l]]\n' + '      [= \$c [\$net:close \$s]]\n' +
		'      [= \$cl [\$net:close \$l]]\n' + '      [= \$la [\$net:local-addr \$s]]\n' +
		'      [= \$ra [\$net:remote-addr \$s]]\n' + '      [= \$lla [\$net:local-addr \$l]]\n' +
		'      [= \$open [\$net:is-open \$s]]\n' + '      [= \$eof [\$net:is-eof \$s]]\n' +
		'  [probe [lb [?splice \$lb]] [rb \$rb] [llb [?splice \$llb]] [c \$c \$cl] [la [?splice \$la]] [ra \$ra] [lla [?splice \$lla]] [open \$open] [eof \$eof] [end]]]\n') or {
		panic(err)
	}
	defer {
		os.rm(prog) or {}
	}
	r := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 ${prog} 2>&1')
	out := r.output
	assert out.contains('[end]'), 'the program did not finish: ${out}'
	lb := snap_section(out, 'lb', 'rb')
	llb := snap_section(out, 'llb', 'c')
	assert lb.contains('[addr '), 'local-addr of the open dialed socket: ${out}'
	assert llb.contains('[addr '), 'local-addr of the open listener: ${out}'
	assert snap_section(out, 'la', 'ra') == lb, 'local-addr after close answers the snapshot: ${out}'
	assert snap_section(out, 'ra', 'lla') == snap_section(out, 'rb', 'llb'), 'remote-addr after close answers what it answered open: ${out}'
	assert snap_section(out, 'lla', 'open') == llb, 'a closed listener local-addr answers the snapshot: ${out}'
	assert snap_section(out, 'open', 'eof') == ' false', 'is-open after close: ${out}'
	assert snap_section(out, 'eof', 'end') == ' true', 'is-eof after close (net.md §2.5): ${out}'
}
