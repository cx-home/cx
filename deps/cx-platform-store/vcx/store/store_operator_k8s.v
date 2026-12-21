module store

import net.http
import net.urllib
import os
import time

// store_operator_k8s.v — the operator run loop's Kubernetes side
// (cx-private#2036 row O3, slice S7 piece 4): reads the CxStoreCluster, the
// Helm chart's StatefulSet and its Pods, and applies store_operator_effects'
// k8s effects, over the API server with the pod's service-account token.

// K8sApi — an API server and the token presented to it
pub struct K8sApi {
pub:
	base  string // https://<KUBERNETES_SERVICE_HOST>:<port>, or a test server
	token string
	ca    string // the API server's CA bundle path ('' = the system roots)
}

// k8s_api_in_cluster — the API server a pod reaches, with the token and CA
// its service account mounts (<sa>/token, <sa>/ca.crt)
pub fn k8s_api_in_cluster(env map[string]string, sa string) !K8sApi {
	host := env['KUBERNETES_SERVICE_HOST'] or { '' }
	port := env['KUBERNETES_SERVICE_PORT'] or { '443' }
	if host == '' {
		return error('E_OPERATOR: KUBERNETES_SERVICE_HOST is unset (not in a pod)')
	}
	tok := os.read_file('${sa}/token') or {
		return error('E_OPERATOR: no service-account token at ${sa}/token')
	}
	return K8sApi{
		base:  'https://${host}:${port}'
		token: tok.trim_space()
		ca:    '${sa}/ca.crt'
	}
}

fn (a K8sApi) call(method http.Method, path string, ctype string, body string) !(int, string) {
	mut req := http.new_request(method, a.base + path, body)
	req.add_header(.authorization, 'Bearer ${a.token}')
	req.add_header(.accept, 'application/json')
	if ctype != '' {
		req.add_header(.content_type, ctype)
	}
	if a.ca != '' {
		req.verify = a.ca
	}
	req.read_timeout = 10 * time.second
	req.write_timeout = 10 * time.second
	resp := req.do() or { return error('E_OPERATOR: ${method} ${path}: ${err.msg()}') }
	return resp.status_code, resp.body
}

fn (a K8sApi) get(path string) !string {
	code, body := a.call(.get, path, '', '')!
	if code != 200 {
		return error('E_OPERATOR: GET ${path}: status ${code}: ${body.limit(200)}')
	}
	return body
}

// read_cluster — the CxStoreCluster, its StatefulSet and its Pods, as JSON
pub fn (a K8sApi) read_cluster(namespace string, name string) !(string, string, string) {
	c := a.get('/apis/cx.dev/v1/namespaces/${namespace}/cxstoreclusters/${name}')!
	s := a.get('/apis/apps/v1/namespaces/${namespace}/statefulsets/${name}')!
	sel := urllib.query_escape('app.kubernetes.io/instance=${name}')
	p := a.get('/api/v1/namespaces/${namespace}/pods?labelSelector=${sel}')!
	return c, s, p
}

// apply — one k8s effect; a delete of what is already gone is done
pub fn (a K8sApi) apply(e OpEffect) ! {
	if e.kind != 'k8s' {
		return error('E_OPERATOR: a ${e.kind} effect is not the API server\'s (${e.text()})')
	}
	patch_ct := if e.ctype != '' { e.ctype } else { 'application/merge-patch+json' }
	method, ctype := match e.verb {
		'PATCH' {
			http.Method.patch, patch_ct
		}
		'DELETE' {
			http.Method.delete, ''
		}
		'POST' {
			http.Method.post, 'application/json'
		}
		else {
			return error('E_OPERATOR: an unknown k8s verb in ${e.text()}')
		}
	}

	code, body := a.call(method, e.path, ctype, e.body)!
	if code / 100 == 2 || (method == .delete && code == 404) {
		return
	}
	return error('E_OPERATOR: ${e.text()}: status ${code}: ${body.limit(200)}')
}
