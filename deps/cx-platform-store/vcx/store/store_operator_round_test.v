module store

import net
import net.http
import sync
import time

// cx-private#2036 row O3, slice S7 piece 4: one operator round — read the
// cluster over the API, the nodes' status through the store, step, apply each
// effect where it belongs (k8s to the API server, store to the store side).

const rnd_sts_v0 = '{"metadata":{"name":"cxs","namespace":"db"},"spec":{"replicas":3,"template":{"spec":{"containers":[{"name":"cx-store","image":"r/cxstore:0.19.0"}]}}}}'

fn rnd_pod(n int) string {
	return '{"metadata":{"name":"cxs-${n}"},"spec":{"containers":[{"name":"cx-store","image":"r/cxstore:0.19.0"}]},"status":{"conditions":[{"type":"Ready","status":"True"}]}}'
}

struct RndApi {
mut:
	mu      &sync.Mutex = sync.new_mutex()
	cluster string
	calls   []string
}

fn (mut f RndApi) handle(req http.Request) http.Response {
	f.mu.lock()
	defer {
		f.mu.unlock()
	}
	if req.method != .get {
		f.calls << '${req.method} ${req.url} ${req.data}'
	}
	body := match true {
		req.url.contains('/cxstoreclusters/') { f.cluster }
		req.url.contains('/statefulsets/') { rnd_sts_v0 }
		req.url.contains('/pods?') { '{"items":[${rnd_pod(0)},${rnd_pod(1)},${rnd_pod(2)}]}' }
		else { '{}' }
	}

	return http.new_response(body: body)
}

struct RndStore {
mut:
	applied []string
}

fn (mut s RndStore) status(pods []string, groups []string) !map[string]OpNodeStatus {
	mut m := map[string]OpNodeStatus{}
	for p in pods {
		m[p] = OpNodeStatus{
			caught_up:   true
			leases:      if p == 'cxs-0' { 1 } else { 0 }
			cert_serial: 's1'
		}
	}
	return m
}

fn (mut s RndStore) apply(e OpEffect) ! {
	s.applied << e.text()
}

// stopped and joined, not closed (cx-private#2039, as store_operator_k8s_test.v):
// a closed server's accept loop can accept on the next test's listener fd.
fn rnd_server_done(mut s http.Server, t thread) {
	s.stop()
	t.wait()
}

fn rnd_server(cluster string) (&http.Server, &RndApi, int, thread) {
	mut f := &RndApi{
		cluster: cluster
	}
	mut s := &http.Server{
		addr: '127.0.0.1:0'
		// a listener made here: a zero listener's address is fd 0's, and with
		// stdin a socket listen_and_serve took it for one already open and never
		// listened (a 'unix addr has no port' panic)
		listener:       net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
		handler:        f
		accept_timeout: 200 * time.millisecond
	}
	t := spawn s.listen_and_serve()
	s.wait_till_running(max_retries: 3000) or { panic(err) }
	return s, f, s.listener.addr() or { panic(err) }.port() or { panic(err) }, t
}

fn test_a_round_scales_up_through_the_api() {
	mut srv, mut f, port, t :=
		rnd_server('{"metadata":{"name":"cxs"},"spec":{"version":"0.19.0","nodes":4,"certSerial":"s1"}}')
	defer {
		rnd_server_done(mut srv, t)
	}
	mut sio := &RndStore{}
	mut st := OpRoundState{}
	r := store_operator_round(K8sApi{ base: 'http://127.0.0.1:${port}' }, mut sio, 'db', 'cxs', [
		'g',
	], 60_000, 0, mut st)!
	assert r.actions.map(it.kind) == ['join'], r.actions.str()
	f.mu.lock()
	calls := f.calls.clone()
	f.mu.unlock()
	assert calls == [
		'PATCH /apis/apps/v1/namespaces/db/statefulsets/cxs/scale {"spec":{"replicas":4}}',
	], calls.str()
	assert sio.applied.len == 0
}

fn test_a_round_upgrades_the_template_then_drains_one_node() {
	mut srv, mut f, port, t :=
		rnd_server('{"metadata":{"name":"cxs"},"spec":{"version":"0.19.1","nodes":3,"certSerial":"s1"}}')
	defer {
		rnd_server_done(mut srv, t)
	}
	mut sio := &RndStore{}
	mut st := OpRoundState{}
	r := store_operator_round(K8sApi{ base: 'http://127.0.0.1:${port}' }, mut sio, 'db', 'cxs', [
		'g',
	], 60_000, 0, mut st)!
	assert r.actions.map(it.kind) == ['drain'], r.actions.str()
	f.mu.lock()
	calls := f.calls.clone()
	f.mu.unlock()
	// the template's image first (OnDelete: no pod restarts by itself)
	assert calls.len == 1
		&& calls[0].starts_with('PATCH /apis/apps/v1/namespaces/db/statefulsets/cxs {'), calls.str()
	assert calls[0].contains('r/cxstore:0.19.1')
	assert sio.applied.len == 1 && sio.applied[0].starts_with('store drain cxs-'), sio.applied.str()
}

fn test_a_steady_round_does_nothing() {
	mut srv, mut f, port, t :=
		rnd_server('{"metadata":{"name":"cxs"},"spec":{"version":"0.19.0","nodes":3,"certSerial":"s1"}}')
	defer {
		rnd_server_done(mut srv, t)
	}
	mut sio := &RndStore{}
	mut st := OpRoundState{}
	r := store_operator_round(K8sApi{ base: 'http://127.0.0.1:${port}' }, mut sio, 'db', 'cxs', [
		'g',
	], 60_000, 0, mut st)!
	assert r.actions.len == 0
	assert f.calls.len == 0
	assert sio.applied.len == 0
}
