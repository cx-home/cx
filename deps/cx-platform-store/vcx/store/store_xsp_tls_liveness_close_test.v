module store

import net
import net.mbedtls
import os
import time
import code {
	caps_set_all,
	net_close_id,
	net_handle_id,
}

// cx-private#2036 row O3, S7 piece 7 (proc-tls-rotate, box-2 18:2x ET 11-18, 2 of 2): over
// TLS a store daemon died with `signal 11` in its XSP reader right after
// 'connection 1 missed the liveness window ... closing'. The sweeper (or a
// failed writer, or the shutdown) closes a connection with net_close_id from
// its own thread while that connection's reader thread is inside
// xsp_read_frame: for a TLS socket the close frees the mbedtls context the
// reader is reading from (a cleartext close only invalidates an fd). A
// connection closed from another thread must only wake its reader; the
// reader frees the handle once it is out of its read, and the daemon lives.

@[heap]
struct TlcStop {
mut:
	stop bool
	done bool
}

fn tlc_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

fn tlc_pem(dir string) !(string, string) {
	r := os.execute('openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost -keyout ${dir}/k.pem -out ${dir}/c.pem 2>&1')
	if r.exit_code != 0 {
		return error('openssl: ${r.output}')
	}
	return os.read_file('${dir}/c.pem')!, os.read_file('${dir}/k.pem')!
}

fn tlc_first_conn(mut srv StoreXspServer) int {
	srv.mu.lock()
	defer {
		srv.mu.unlock()
	}
	for id, _ in srv.conns {
		return id
	}
	return 0
}

fn test_a_tls_connection_closed_by_the_sweeper_while_its_reader_reads_does_not_kill_the_daemon() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx_tlc_${os.getpid()}')
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	cert, key := tlc_pem(dir)!
	port := tlc_free_port()
	assert port != 0
	server := svc_listen_tls('tls://127.0.0.1:${port}', cert, key, '')
	assert !svc_is_err(server), 'listen: ${svc_err_text(server)}'
	mut srv := new_store_xsp_server(XspConfig{
		enabled:      true
		addr:         '127.0.0.1:${port}'
		handshake_ms: 1000
	}, ServeContext{})
	mut flag := &TlcStop{}
	spawn fn [mut srv, server, mut flag] () {
		store_xsp_accept_loop(mut srv, server, fn [flag] () bool {
			return flag.stop
		})
		flag.done = true
	}()
	// a peer that completes the TLS handshake and then sends nothing
	mut cl := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate: false
	})!
	cl.dial('127.0.0.1', port)!
	mut id := 0
	for _ in 0 .. 200 {
		id = tlc_first_conn(mut srv)
		if id != 0 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert id != 0, 'the TLS connection was accepted'
	// its reader is now in xsp_read_frame; the sweeper closes it from its own thread
	time.sleep(200 * time.millisecond)
	srv.mu.lock()
	sx_close_conn_locked(mut srv, id)
	srv.mu.unlock()
	// the reader leaves its read (the close wakes it, or the 5 s handshake
	// budget ends it) and must find its connection closed, not freed under it
	time.sleep((xsp_handshake_budget_ms + 1500) * time.millisecond)
	srv.mu.lock()
	left := srv.conns.len
	srv.mu.unlock()
	assert left == 0, 'the closed connection is gone (${left} left)'
	cl.shutdown() or {}
	flag.stop = true
	mut c3 := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate: false
	})!
	c3.dial('127.0.0.1', port) or {}
	c3.shutdown() or {}
	net_close_id(net_handle_id(server) or { -1 })
}
