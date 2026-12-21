module store

import net
import net.http
import sync
import time

// cx-private#2036 row O3, slice S7 piece 4 (the Kubernetes side): the run loop
// reads the CxStoreCluster, the StatefulSet and its Pods, and applies the k8s
// effects, over the API server with the pod's service-account token. Here
// against a fake API server that records each call.

const k8s_t_cluster = '{"kind":"CxStoreCluster","metadata":{"name":"cxs","namespace":"db"},"spec":{"version":"0.19.1","nodes":3}}'

const k8s_t_sts = '{"metadata":{"name":"cxs","namespace":"db"},"spec":{"replicas":3}}'

const k8s_t_pods = '{"kind":"PodList","items":[{"metadata":{"name":"cxs-0"}}]}'

struct FakeApi {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	calls []string
}

fn (mut f FakeApi) handle(req http.Request) http.Response {
	f.mu.lock()
	f.calls << '${req.method} ${req.url} auth=${req.header.get(.authorization) or { '' }} ct=${req.header.get(.content_type) or {
		''
	}} ${req.data}'
	f.mu.unlock()
	body := match true {
		req.url.contains('/cxstoreclusters/') { k8s_t_cluster }
		req.url.ends_with('/statefulsets/cxs') && req.method == .get { k8s_t_sts }
		req.url.contains('/pods?labelSelector=') { k8s_t_pods }
		req.url.contains('/pods/missing') { '' }
		else { '{}' }
	}

	mut r := http.new_response(body: body)
	if req.url.contains('/pods/missing') {
		r.set_status(.not_found)
	}
	return r
}

// The fake's server is stopped, not closed, and its accept loop joined before
// the next test listens (cx-private#2039): close() frees the listener's fd at
// once while the loop may still be in its 200 ms wait on that fd number; on
// Linux the next test's listener reuses the number, the old loop accepts on it
// and the old FakeApi records the calls. stop() lets the loop close its own
// listener when it leaves; wait() makes sure it has.
fn k8s_fake_done(mut s http.Server, t thread) {
	s.stop()
	t.wait()
}

fn k8s_fake() (&http.Server, &FakeApi, int, thread) {
	mut f := &FakeApi{}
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
	port := s.wait_till_running(max_retries: 3000) or { panic(err) }
	_ = port
	return s, f, s.listener.addr() or { panic(err) }.port() or { panic(err) }, t
}

fn test_the_run_loop_reads_the_cluster_over_the_api() {
	mut s, mut f, port, t := k8s_fake()
	defer {
		k8s_fake_done(mut s, t)
	}
	api := K8sApi{
		base:  'http://127.0.0.1:${port}'
		token: 'tok-1'
	}
	c, sts, pods := api.read_cluster('db', 'cxs')!
	assert c == k8s_t_cluster
	assert sts == k8s_t_sts
	assert pods.contains('cxs-0')
	f.mu.lock()
	calls := f.calls.clone()
	f.mu.unlock()
	assert calls.len == 3, calls.str()
	assert calls[0].starts_with('GET /apis/cx.dev/v1/namespaces/db/cxstoreclusters/cxs auth=Bearer tok-1'), calls[0]
	assert calls[1].starts_with('GET /apis/apps/v1/namespaces/db/statefulsets/cxs auth=Bearer tok-1'), calls[1]
	assert calls[2].starts_with('GET /api/v1/namespaces/db/pods?labelSelector=app.kubernetes.io%2Finstance%3Dcxs auth=Bearer tok-1'), calls[2]
}

fn test_the_run_loop_applies_the_k8s_effects() {
	mut s, mut f, port, t := k8s_fake()
	defer {
		k8s_fake_done(mut s, t)
	}
	api := K8sApi{
		base:  'http://127.0.0.1:${port}'
		token: 'tok-2'
	}
	k := OpK8s{
		namespace:   'db'
		statefulset: 'cxs'
		replicas:    3
		groups:      ['g']
	}
	effs := store_operator_effects(OpAction{ kind: 'join', node: 'cxs-3' }, k)
	assert effs.len == 1
	api.apply(effs[0])!
	api.apply(op_k8s_delete(k, 'pods', 'cxs-1'))!
	// a delete of what is already gone is done, not an error
	api.apply(op_k8s_delete(k, 'pods', 'missing'))!
	// a store effect is not the API server's
	api.apply(OpEffect{ kind: 'store', verb: 'drain', body: 'cxs-1 g' }) or {
		assert err.msg().contains('store'), err.msg()
		f.mu.lock()
		calls := f.calls.clone()
		f.mu.unlock()
		assert calls.len == 3, calls.str()
		assert calls[0] == 'PATCH /apis/apps/v1/namespaces/db/statefulsets/cxs/scale auth=Bearer tok-2 ct=application/merge-patch+json {"spec":{"replicas":4}}', calls[0]
		assert calls[1].starts_with('DELETE /api/v1/namespaces/db/pods/cxs-1 auth=Bearer tok-2'), calls[1]
		return
	}
	assert false, 'a store effect went to the API server'
}

fn test_in_cluster_config_reads_the_service_account() {
	api := k8s_api_in_cluster({
		'KUBERNETES_SERVICE_HOST': '10.0.0.1'
		'KUBERNETES_SERVICE_PORT': '443'
	}, '/nonexistent-sa') or {
		assert err.msg().contains('/nonexistent-sa/token'), err.msg()
		return
	}
	assert false, 'an in-cluster config with no token: ${api.base}'
}
