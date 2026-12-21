module fabric

import cx
import code { bus_attr, bus_int, bus_str, caps_set_all, is_err_value, render_canonical, xsp_text_frame_bytes }
import identity { session_kv }
import net
import net.http
import os
import testenv
import time

// https://github.com/cx-home/cx-platform-fabric/issues/23 — one served
// fabric:publish allocated about 15 KB plus 14 bytes a payload byte on the
// client (box-2, 12-08: 15.3 KB at 16 B, 28.8 KB at 1 KB, 128.4 KB at 8 KB).
// The request frame was built as canonical text, copied into a text node,
// copied to octets, framed, imaged as a hex bytes value and read back to
// octets; every reply read made a fresh 4 KB block. The bar: at most 8 KB
// plus 3 bytes a payload byte for one publish, every client thread counted
// (the collector's allocated-bytes total), the daemon a process of its own.

const pa_host_did = 'did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT' // RFC 8032 TEST 2
const pa_host_seed_hex = '4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb'
const pa_client_did = 'did:key:z6MktwupdmLXVVqTzCw4i46r4uGyosGXRnR3XjN4Zq7oMMsw' // RFC 8032 TEST 1
const pa_client_seed_hex = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60'

fn pa_free_base() int {
	for _ in 0 .. 64 {
		mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { continue }
		a := l.addr() or {
			l.close() or {}
			continue
		}
		base := int(a.port() or { 0 })
		l.close() or {}
		if base > 0 && base + 2 < 65535 {
			return base
		}
	}
	panic('no free port')
}

// pa_boot starts `cx fabric-serve` (testenv's cx) on a fresh port pair and
// waits for its /ready.
fn pa_boot(tmp string) (int, &os.Process) {
	cxbin := testenv.cx_bin()
	os.setenv('CX_FABRIC_SEED', pa_host_seed_hex, true)
	for _ in 0 .. 4 {
		port := pa_free_base()
		cfg := os.join_path(tmp, 'fabric.service.cx')
		os.write_file(cfg, '[fabric-service
  [bind addr="127.0.0.1:${port}"]
  [health addr="127.0.0.1:${port + 1}"]
  [identity did="${pa_host_did}" seed-env="CX_FABRIC_SEED"]
  [policy mode="mutual"]
  [limits pending-window=32 liveness-ms=30000]
  [fabrics [fabric name="main" store="mem://pa23" tenant="acme"]]
  [principals
    [principal did="${pa_client_did}"
      [grant action="publish" scope="*"]
      [grant action="consume" scope="*"]
      [grant action="observe" scope="*"]]]]') or {
			panic('config: ${err}')
		}
		mut proc := os.new_process('/bin/sh')
		proc.set_args(['-c',
			'exec "${cxbin}" fabric-serve --config "${cfg}" --allow-net=127.0.0.1:${port} --allow-net=127.0.0.1:${port + 1} --allow-env >"${tmp}/daemon.log" 2>&1'])
		proc.run()
		testenv.reap_with_parent(proc.pid.str())
		for _ in 0 .. 100 {
			time.sleep(100 * time.millisecond)
			r := http.get('http://127.0.0.1:${port + 1}/ready') or { continue }
			if r.status_code == 200 && r.body.contains('[accepting true]') {
				return port, proc
			}
			if !proc.is_alive() {
				break
			}
		}
		proc.signal_kill()
	}
	panic('fabric-serve never came up: ${os.read_file(os.join_path(tmp, 'daemon.log')) or {
		''
	}}')
}

fn pa_event(k int, body string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'order'
		attrs: [bus_attr('k', k.str())]
		items: [bus_str(body)]
	})
}

// pa_publish_n publishes n events of `body` and answers the collector's
// allocated bytes over the n calls.
fn pa_publish_n(h cx.Node, n int, body string) u64 {
	att := cx.mk_empty_map()
	stream := bus_str('orders')
	a0 := gc_total_allocated()
	for k in 0 .. n {
		r := fabric_stdlib_builtin('fabric-publish', [h, stream, pa_event(k, body), att]) or {
			panic('publish unrouted')
		}
		assert r.is_element() && r.element().name == 'receipt', 'publish ${k}: ${render_canonical(r)}'
	}
	return gc_total_allocated() - a0
}

fn test_one_served_publish_allocates_at_most_8_kb_plus_3_bytes_a_payload_byte() {
	tmp := os.join_path(os.temp_dir(), 'cx-fabric-pa23-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	port, mut daemon := pa_boot(tmp)
	defer {
		daemon.signal_kill()
		os.unsetenv('CX_FABRIC_SEED')
		os.rmdir_all(tmp) or {}
	}
	// the client dials loopback in-process: the grant `--allow-all` gives a
	// cx program (a bare test process holds no net grant, so the dial's
	// private-range check refused it)
	caps_set_all()
	h := fabric_stdlib_builtin('fabric-open', [bus_str('xsp://127.0.0.1:${port}'),
		cx.mk_map([session_kv('tenant', bus_str('acme')),
			session_kv('did', bus_str(pa_client_did)),
			session_kv('seed', bus_str(pa_client_seed_hex)),
			session_kv('responder', bus_str(pa_host_did))])]) or { panic('open unrouted') }
	assert !is_err_value(h) && (fab_handle_of(h, 'fabric') or { -1 }) >= 0, 'open: ${render_canonical(h)}'
	mut fails := []string{}
	for size in [16, 1024, 8192] {
		body := 'x'.repeat(size)
		pa_publish_n(h, 300, body) // warm: the handle's maps and the reader's buffers
		short := pa_publish_n(h, 200, body)
		long := pa_publish_n(h, 1200, body)
		per := (i64(long) - i64(short)) / 1000
		bar := i64(8192 + 3 * size)
		eprintln('PA23 payload=${size} B per-publish=${per} B bar=${bar} B')
		if per > bar {
			fails << 'payload ${size} B: ${per} B a publish, bar ${bar} B'
		}
	}
	fabric_stdlib_builtin('fabric-close', [h]) or {}
	assert fails.len == 0, fails.join('; ')
}

// the frame written in one block is byte for byte the frame the shared encoder
// makes, for every frame type the client writes, whatever the size hint
fn test_the_one_block_frame_is_the_shared_encoders_frame() {
	quoted := cx.mk_element(cx.Element{
		name:  'msg'
		attrs: [bus_attr('who', "it's \"here\""), bus_attr('n', '12')]
		items: [bus_str('line one\nline "two" \\ é ✓'), bus_int(42),
			cx.mk_element(cx.Element{
			name:  'inner'
			items: [bus_str('')]
		})]
	})
	payloads := [pa_event(7, 'x'.repeat(16)), pa_event(8, 'y'.repeat(9000)), quoted,
		fab_publish_verb('orders', quoted, cx.mk_map([session_kv('actor', bus_str('me'))])),
		fab_publish_verb('tenant/a.b', pa_event(1, 'z'), cx.mk_empty_map())]
	for i, p in payloads {
		for ftype in ['request', 'reply', 'error', 'ping'] {
			for sid in [i64(0), 1, 255, 65536, 9223372036854775807] {
				want := xsp_text_frame_bytes(ftype, sid, p) or { panic('encode') }
				for hint in [0, 1, 40, want.len, 5 * want.len] {
					got := fab_text_frame_bytes(ftype, sid, p, hint) or { panic('fab encode') }
					assert got == want, 'payload ${i} type ${ftype} stream ${sid} hint ${hint}'
				}
			}
		}
	}
	assert fab_text_frame_bytes('no-such-type', 1, quoted, 0) == none
}
