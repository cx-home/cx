module main

import os
import testenv
import time
import net
import net.mbedtls
import net.unix

// https://github.com/cx-home/cx-platform-net/issues/34 (net.md §3): local-addr answers a
// socket's OWN end (a connected socket yields a singleton), remote-addr its peer (the empty
// node-set only if never connected). An accepted socket answered neither; a dialed one
// answered the address it dialed as its local-addr and no remote-addr. Each side is read
// against what the V end of the same connection sees.

fn ends_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	p := l.addr() or { panic(err) }.port() or { panic(err) }
	l.close() or {}
	return int(p)
}

fn ends_section(out string, name string, next string) string {
	return out.all_after('[${name}').all_before('] [${next}')
}

// ends_run_accepting starts prog (which accepts one connection and prints) in the
// background, dials it with dial, and answers the program's output and the V end's
// (local port, peer port). The program ends by itself once it has accepted.
fn ends_run_accepting(prog string, port int, dial fn (int) !(int, int)) (string, int, int) {
	log := prog + '.out'
	os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 ${prog} >${log} 2>&1 &')
	defer {
		os.rm(log) or {}
	}
	for _ in 0 .. 50 {
		mine, theirs := dial(port) or {
			time.sleep(100 * time.millisecond)
			continue
		}
		mut out := ''
		for _ in 0 .. 50 {
			out = os.read_file(log) or { '' }
			if out.contains('[end]') || out.contains('CXER') {
				break
			}
			time.sleep(100 * time.millisecond)
		}
		return out, mine, theirs
	}
	return 'never dialed: ${os.read_file(log) or { '' }}', 0, 0
}

const ends_accept_prog = '[?lib \'cx-platform/net\' as=net]\n' +
	'[?let [= \$l [\$net:LISTEN "SCHEME://127.0.0.1:PORT" OPTS]]\n' +
	'      [= \$s [\$net:accept \$l]]\n' +
	'      [= \$la [\$net:local-addr \$s]]\n' + '      [= \$ra [\$net:remote-addr \$s]]\n' +
	'      [= \$c [\$net:close \$s]]\n' + '      [= \$cl [\$net:close \$l]]\n' +
	'  [probe [la [?splice \$la]] [ra \$ra] [c \$c \$cl] [end]]]\n'

fn ends_check_accepted(out string, port int, v_local int) {
	assert out.contains('[end]'), 'the program did not finish: ${out}'
	la := ends_section(out, 'la', 'ra')
	ra := ends_section(out, 'ra', 'c')
	assert la.contains("host='127.0.0.1'") && la.contains('port=${port} '), 'an accepted socket local-addr = its own end (the listener port ${port}): ${out}'
	assert ra.contains("host='127.0.0.1'") && ra.contains('port=${v_local} '), 'an accepted socket remote-addr = the peer (port ${v_local}): ${out}'
}

fn test_an_accepted_tcp_socket_answers_its_own_end_and_its_peer() {
	port := ends_free_port()
	prog := os.join_path(os.temp_dir(), 'cx_net_ends_accept_${os.getpid()}.cx')
	os.write_file(prog, ends_accept_prog.replace('LISTEN', 'listen-tcp').replace('SCHEME',
		'tcp').replace('PORT', '${port}').replace('OPTS', '{}')) or { panic(err) }
	defer {
		os.rm(prog) or {}
	}
	out, v_local, _ := ends_run_accepting(prog, port, fn (p int) !(int, int) {
		mut c := net.dial_tcp('127.0.0.1:${p}')!
		mine := int(c.addr()!.port()!)
		time.sleep(300 * time.millisecond)
		c.close() or {}
		return mine, p
	})
	ends_check_accepted(out, port, v_local)
}

fn test_an_accepted_tls_socket_answers_its_own_end_and_its_peer() {
	pair := gen_tls_loopback_pair()
	port := ends_free_port()
	prog := os.join_path(os.temp_dir(), 'cx_net_ends_accept_tls_${os.getpid()}.cx')
	os.write_file(prog, ends_accept_prog.replace('LISTEN', 'listen-tls').replace('SCHEME',
		'tls').replace('PORT', '${port}').replace('OPTS', '{tls: {cert: "${pair.cert_path}", key: "${pair.key_path}"}}')) or {
		panic(err)
	}
	defer {
		os.rm(prog) or {}
	}
	out, v_local, _ := ends_run_accepting(prog, port, fn (p int) !(int, int) {
		mut ssl := mbedtls.new_ssl_conn(validate: false)!
		ssl.dial('127.0.0.1', p)!
		mine := int(ssl.addr()!.port()!)
		time.sleep(300 * time.millisecond)
		ssl.shutdown() or {}
		return mine, p
	})
	ends_check_accepted(out, port, v_local)
}

const ends_dial_prog = '[?lib \'cx-platform/net\' as=net]\n' +
	'[?let [= \$s [\$net:DIAL "SCHEME://127.0.0.1:PORT" OPTS]]\n' +
	'      [= \$la [\$net:local-addr \$s]]\n' + '      [= \$ra [\$net:remote-addr \$s]]\n' +
	'      [= \$c [\$net:close \$s]]\n' + '  [probe [la [?splice \$la]] [ra \$ra] [c \$c] [end]]]\n'

fn ends_check_dialed(out string, peer_port int) {
	assert out.contains('[end]'), 'the program did not finish: ${out}'
	la := ends_section(out, 'la', 'ra')
	ra := ends_section(out, 'ra', 'c')
	assert la.contains("host='127.0.0.1'") && !la.contains('port=${peer_port} '), 'a dialed socket local-addr = its OWN end, never the peer port ${peer_port}: ${out}'
	assert ra.contains("host='127.0.0.1'") && ra.contains('port=${peer_port} '), 'a dialed socket remote-addr = the peer it connected to (port ${peer_port}): ${out}'
}

fn test_a_dialed_tcp_socket_answers_its_own_end_and_its_peer() {
	mut peer := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	defer {
		peer.close() or {}
	}
	pport := int(peer.addr() or { panic(err) }.port() or { panic(err) })
	prog := os.join_path(os.temp_dir(), 'cx_net_ends_dial_${os.getpid()}.cx')
	os.write_file(prog, ends_dial_prog.replace('DIAL', 'dial-tcp').replace('SCHEME', 'tcp').replace('PORT',
		'${pport}').replace('OPTS', '{}')) or { panic(err) }
	defer {
		os.rm(prog) or {}
	}
	r := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 ${prog} 2>&1')
	ends_check_dialed(r.output, pport)
}

fn ends_tls_accept_one(mut l mbedtls.SSLListener) {
	mut c := l.accept() or { return }
	time.sleep(500 * time.millisecond)
	c.shutdown() or {}
}

fn test_a_dialed_tls_socket_answers_its_own_end_and_its_peer() {
	pair := gen_tls_loopback_pair()
	mut l := mbedtls.new_ssl_listener('127.0.0.1:0', mbedtls.SSLConnectConfig{
		cert:     pair.cert_path
		cert_key: pair.key_path
		validate: false
	}) or { panic(err) }
	pport := int(l.addr() or { panic(err) }.port() or { panic(err) })
	t := spawn ends_tls_accept_one(mut l)
	prog := os.join_path(os.temp_dir(), 'cx_net_ends_dial_tls_${os.getpid()}.cx')
	os.write_file(prog, ends_dial_prog.replace('DIAL', 'dial-tls').replace('SCHEME', 'tls').replace('PORT',
		'${pport}').replace('OPTS', '{tls: {verify: false}}')) or { panic(err) }
	defer {
		os.rm(prog) or {}
	}
	r := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 ${prog} 2>&1')
	t.wait()
	l.shutdown() or {}
	ends_check_dialed(r.output, pport)
}

// Unix-domain stream (net.md §2.2 [addr path=… family="unix"], §3.3): the listener's
// local-addr is its bound path; an accepted socket's local-addr is that path and its
// remote-addr the peer — an unnamed client end answers [addr path='' family=unix];
// a dialed socket's remote-addr is the path it connected to and its local-addr its own
// (unnamed) end. All of them answered no address at all.
const ends_unix_accept_prog = '[?lib \'cx-platform/net\' as=net]\n' +
	'[?let [= \$l [\$net:listen-unix "SOCK" {}]]\n' +
	'      [= \$ll [\$net:local-addr \$l]]\n' + '      [= \$s [\$net:accept \$l]]\n' +
	'      [= \$la [\$net:local-addr \$s]]\n' + '      [= \$ra [\$net:remote-addr \$s]]\n' +
	'      [= \$c [\$net:close \$s]]\n' + '      [= \$cl [\$net:close \$l]]\n' +
	'  [probe [ll [?splice \$ll]] [la [?splice \$la]] [ra \$ra] [c \$c \$cl] [end]]]\n'

fn test_unix_listener_and_accepted_socket_answer_their_ends() {
	$if windows {
		return
	}
	sock := os.join_path(os.temp_dir(), 'cx_ends_u${os.getpid()}.sock')
	os.rm(sock) or {}
	prog := os.join_path(os.temp_dir(), 'cx_net_ends_accept_unix_${os.getpid()}.cx')
	os.write_file(prog, ends_unix_accept_prog.replace('SOCK', sock)) or { panic(err) }
	log := prog + '.out'
	os.execute('${testenv.cx_bin()} --allow-net ${prog} >${log} 2>&1 &')
	defer {
		os.rm(prog) or {}
		os.rm(log) or {}
		os.rm(sock) or {}
	}
	mut out := ''
	for _ in 0 .. 50 {
		mut c := unix.connect_stream(sock) or {
			time.sleep(100 * time.millisecond)
			continue
		}
		for _ in 0 .. 50 {
			out = os.read_file(log) or { '' }
			if out.contains('[end]') || out.contains('CXER') {
				break
			}
			time.sleep(100 * time.millisecond)
		}
		c.close() or {}
		break
	}
	assert out.contains('[end]'), 'the program did not finish: ${out}'
	ll := ends_section(out, 'll', 'la')
	la := ends_section(out, 'la', 'ra')
	ra := ends_section(out, 'ra', 'c')
	assert ll.contains("path='${sock}'") && ll.contains('family=unix'), 'a unix listener local-addr = its bound path ${sock}: ${out}'
	assert la.contains("path='${sock}'") && la.contains('family=unix'), 'an accepted unix socket local-addr = the bound path ${sock}: ${out}'
	assert ra.contains('family=unix') && ra.contains("path=''"), 'an accepted unix socket remote-addr = its (unnamed) peer, never empty: ${out}'
}

fn ends_unix_accept_one(mut l unix.StreamListener) {
	mut c := l.accept() or { return }
	time.sleep(500 * time.millisecond)
	c.close() or {}
}

fn test_a_dialed_unix_socket_answers_its_own_end_and_its_peer() {
	$if windows {
		return
	}
	sock := os.join_path(os.temp_dir(), 'cx_ends_d${os.getpid()}.sock')
	os.rm(sock) or {}
	mut l := unix.listen_stream(sock, unix.ListenOptions{}) or { panic(err) }
	t := spawn ends_unix_accept_one(mut l)
	prog := os.join_path(os.temp_dir(), 'cx_net_ends_dial_unix_${os.getpid()}.cx')
	os.write_file(prog, ends_dial_prog.replace('DIAL', 'dial-unix').replace('"SCHEME://127.0.0.1:PORT"',
		'"${sock}"').replace('OPTS', '{}')) or { panic(err) }
	defer {
		os.rm(prog) or {}
		os.rm(sock) or {}
	}
	r := os.execute('${testenv.cx_bin()} --allow-net ${prog} 2>&1')
	t.wait()
	l.close() or {}
	out := r.output
	assert out.contains('[end]'), 'the program did not finish: ${out}'
	la := ends_section(out, 'la', 'ra')
	ra := ends_section(out, 'ra', 'c')
	assert ra.contains("path='${sock}'") && ra.contains('family=unix'), 'a dialed unix socket remote-addr = the path it connected to ${sock}: ${out}'
	assert la.contains('family=unix') && la.contains("path=''"), 'a dialed unix socket local-addr = its own (unnamed) end, never the peer path: ${out}'
}
