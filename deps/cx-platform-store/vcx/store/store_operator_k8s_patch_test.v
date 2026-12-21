module store

import net
import net.http
import sync
import time
import x.json2

// cx-platform-store#85: the upgrade's image PATCH must change the image and
// nothing else. Here the fake API server keeps one StatefulSet and applies
// each PATCH with the semantics its Content-Type names, as the API server
// does: application/merge-patch+json (RFC 7386) replaces a list whole;
// application/strategic-merge-patch+json merges the lists the StatefulSet's
// schema keys (containers and volumes by name, volumeMounts by mountPath, env
// by name) item by item; any other type is refused (415). The test reads the
// StatefulSet back after the patch: its container keeps its command, args and
// mounts. (store_operator_effect_test.v asserts the patch text alone, which
// cannot see a list replaced.)

const k85_sts = '{"metadata":{"name":"cxs","namespace":"db"},"spec":{"replicas":3,"updateStrategy":{"type":"RollingUpdate"},"template":{"spec":{"containers":[{"name":"cx-store","image":"cxstore:1","command":["cx"],"args":["store-serve","--k8s-pod","--allow-all"],"env":[{"name":"CX_STORE_DIR","value":"/data"}],"volumeMounts":[{"name":"data","mountPath":"/data"}]}],"volumes":[{"name":"cfg","configMap":{"name":"cxs"}}]}}}}'

// the patchMergeKey of each list the StatefulSet's template carries
const k85_merge_keys = {
	'containers':     'name'
	'initContainers': 'name'
	'volumes':        'name'
	'env':            'name'
	'volumeMounts':   'mountPath'
}

fn k85_key(a json2.Any, key string) string {
	m := op_map(a) or { return '' }
	v := m[key] or { return '' }
	return op_str({
		'k': v
	}, 'k')
}

fn k85_merge_list(cur []json2.Any, patch []json2.Any, key string) []json2.Any {
	mut out := cur.clone()
	for p in patch {
		pk := k85_key(p, key)
		mut hit := false
		for i, c in out {
			if pk != '' && k85_key(c, key) == pk {
				out[i] = k85_merge(c, p, true)
				hit = true
				break
			}
		}
		if !hit {
			out << p
		}
	}
	return out
}

// k85_merge — a JSON merge patch (strategic false) or a strategic merge patch
fn k85_merge(target json2.Any, patch json2.Any, strategic bool) json2.Any {
	pm := op_map(patch) or { return patch }
	mut out := map[string]json2.Any{}
	if tm := op_map(target) {
		for k, v in tm {
			out[k] = v
		}
	}
	for k, v in pm {
		if v is json2.Null {
			out.delete(k)
			continue
		}
		if strategic && k in k85_merge_keys {
			if pl := op_arr(v) {
				if cl := op_arr(out[k] or { json2.Any(json2.Null{}) }) {
					out[k] = json2.Any(k85_merge_list(cl, pl, k85_merge_keys[k]))
					continue
				}
			}
		}
		out[k] = k85_merge(out[k] or { json2.Any(json2.Null{}) }, v, strategic)
	}
	return json2.Any(out)
}

struct StsFake {
mut:
	mu  &sync.Mutex = sync.new_mutex()
	sts json2.Any
	cts []string
}

fn (mut f StsFake) handle(req http.Request) http.Response {
	f.mu.lock()
	defer {
		f.mu.unlock()
	}
	ct := req.header.get(.content_type) or { '' }
	mut r := http.new_response(body: '{}')
	if req.method == .get && req.url.ends_with('/statefulsets/cxs') {
		return http.new_response(body: f.sts.json_str())
	}
	if req.method != .patch {
		r.set_status(.method_not_allowed)
		return r
	}
	f.cts << ct
	strategic := match ct {
		'application/merge-patch+json' {
			false
		}
		'application/strategic-merge-patch+json' {
			true
		}
		else {
			r.set_status(.unsupported_media_type)
			return r
		}
	}

	patch := json2.decode[json2.Any](req.data) or {
		r.set_status(.bad_request)
		return r
	}
	if req.url.ends_with('/statefulsets/cxs/scale') {
		// the Scale subresource: spec.replicas is the StatefulSet's
		n := op_path(op_map(patch) or { return r }, 'spec.replicas') or { return r }
		f.sts = k85_merge(f.sts, json2.decode[json2.Any]('{"spec":{"replicas":${n.int()}}}') or {
			return r
		}, false)
	} else if req.url.ends_with('/statefulsets/cxs') {
		f.sts = k85_merge(f.sts, patch, strategic)
	} else {
		r.set_status(.not_found)
	}
	return r
}

// stopped and joined before the next listener (cx-private#2039)
fn k85_fake_done(mut s http.Server, t thread) {
	s.stop()
	t.wait()
}

fn k85_fake() (&http.Server, &StsFake, int, thread) {
	mut f := &StsFake{
		sts: json2.decode[json2.Any](k85_sts) or { panic(err) }
	}
	mut s := &http.Server{
		addr:           '127.0.0.1:0'
		listener:       net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
		handler:        f
		accept_timeout: 200 * time.millisecond
	}
	t := spawn s.listen_and_serve()
	s.wait_till_running(max_retries: 3000) or { panic(err) }
	return s, f, s.listener.addr() or { panic(err) }.port() or { panic(err) }, t
}

fn k85_container(api K8sApi) !map[string]json2.Any {
	s := op_json_obj(api.get('/apis/apps/v1/namespaces/db/statefulsets/cxs')!, 'StatefulSet')!
	cs := op_arr(op_path(s, 'spec.template.spec.containers') or { return error('no containers') }) or {
		return error('containers is not a list')
	}
	assert cs.len == 1, cs.str()
	return op_map(cs[0]) or { return error('the container is not an object') }
}

// the merge semantics the fake applies: a merge patch drops the list's other
// fields, a strategic one keeps them (the test of the test)
fn test_the_fake_applies_each_patch_type_s_list_semantics() {
	base := json2.decode[json2.Any](k85_sts) or { panic(err) }
	p := json2.decode[json2.Any]('{"spec":{"template":{"spec":{"containers":[{"name":"cx-store","image":"cxstore:2"}]}}}}') or {
		panic(err)
	}
	merged := op_map(k85_merge(base, p, false)) or { panic('no object') }
	assert op_str(merged, 'spec.template.spec.containers.0.command') == ''
	strat := op_map(k85_merge(base, p, true)) or { panic('no object') }
	assert op_str(strat, 'spec.template.spec.containers.0.image') == 'cxstore:2'
	assert op_str(strat, 'spec.template.spec.containers.0.command.0') == 'cx'
}

fn test_the_upgrade_patch_keeps_the_container_s_command_args_and_mounts() {
	mut s, mut f, port, t := k85_fake()
	defer {
		k85_fake_done(mut s, t)
	}
	api := K8sApi{
		base:  'http://127.0.0.1:${port}'
		token: 'tok-85'
	}
	k := OpK8s{
		namespace:   'db'
		statefulset: 'cxs'
		replicas:    3
		image:       'cxstore'
		version:     '1'
		groups:      ['g']
	}
	e := store_operator_image_effect(OpCluster{ version: '2', nodes: 3 }, k) or {
		panic('no image patch for a new version')
	}
	api.apply(e)!
	c := k85_container(api)!
	m := {
		'c': json2.Any(c)
	}
	assert op_str(m, 'c.name') == 'cx-store'
	assert op_str(m, 'c.image') == 'cxstore:2'
	// what the merge patch dropped (cxs-0 came back with no program and crash-looped)
	assert op_str(m, 'c.command.0') == 'cx', c.str()
	assert op_str(m, 'c.args.0') == 'store-serve', c.str()
	assert op_str(m, 'c.args.2') == '--allow-all', c.str()
	assert op_str(m, 'c.volumeMounts.0.mountPath') == '/data', c.str()
	assert op_str(m, 'c.env.0.value') == '/data', c.str()
	st := op_json_obj(api.get('/apis/apps/v1/namespaces/db/statefulsets/cxs')!, 'StatefulSet')!
	assert op_str(st, 'spec.updateStrategy.type') == 'OnDelete'
	assert op_str(st, 'spec.template.spec.volumes.0.name') == 'cfg'
	assert op_str(st, 'spec.replicas') == '3'

	// a scale after the upgrade moves the replicas and leaves the template
	api.apply(op_k8s_scale(k, 4))!
	st2 := op_json_obj(api.get('/apis/apps/v1/namespaces/db/statefulsets/cxs')!, 'StatefulSet')!
	assert op_str(st2, 'spec.replicas') == '4'
	assert op_str(st2, 'spec.template.spec.containers.0.command.0') == 'cx'
	f.mu.lock()
	cts := f.cts.clone()
	f.mu.unlock()
	assert cts == ['application/strategic-merge-patch+json', 'application/merge-patch+json'], cts.str()
}
