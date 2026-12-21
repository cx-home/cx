module store

import x.json2

// store_operator_observe.v — the operator run loop's read side (cx-private#2036
// row O3, slice S7 piece 4). One round reads the CxStoreCluster resource, the
// StatefulSet the Helm chart made and its Pods over the Kubernetes API, and
// each node's own store status; store_operator_observe turns them into
// store_operator_step's inputs. Pure over its inputs plus OpRoundState, the
// one thing a round carries to the next: when each Pod was first seen gone,
// so a node's grace is waited out across rounds.

// OpNodeStatus — what a node's store says of itself this round
pub struct OpNodeStatus {
pub:
	caught_up      bool
	leases         int
	cert_serial    string
	decommissioned bool
	reloading      bool
	// groups this node holds the lease of with fewer than op_rf voters
	under_replicated int
}

// OpRoundState — carried from round to round
pub struct OpRoundState {
pub mut:
	gone_since map[string]i64 // pod name -> the round time it was first seen gone
	// pod name -> the uid of the Pod seen gone (cx-private#2036 kind5j): a Pod
	// with another uid on that name is a new one (the StatefulSet recreated a
	// lost ordinal), gone from its own first sighting, not the lost Pod's
	gone_uid map[string]string
}

fn op_json_obj(src string, what string) !map[string]json2.Any {
	v := json2.decode[json2.Any](src) or {
		return error('E_OPERATOR: the ${what} is not JSON: ${err.msg()}')
	}
	return op_map(v) or { return error('E_OPERATOR: the ${what} is not a JSON object') }
}

fn op_map(a json2.Any) ?map[string]json2.Any {
	return match a {
		map[string]json2.Any { a }
		else { none }
	}
}

fn op_arr(a json2.Any) ?[]json2.Any {
	return match a {
		[]json2.Any { a }
		else { none }
	}
}

fn op_path(m map[string]json2.Any, path string) ?json2.Any {
	mut cur := json2.Any(m)
	for key in path.split('.') {
		if cm := op_map(cur) {
			cur = cm[key] or { return none }
		} else if arr := op_arr(cur) {
			i := key.int()
			if i >= arr.len {
				return none
			}
			cur = arr[i]
		} else {
			return none
		}
	}
	return cur
}

fn op_str(m map[string]json2.Any, path string) string {
	v := op_path(m, path) or { return '' }
	return match v {
		string { v }
		else { v.str() }
	}
}

fn op_image_split(image string) (string, string) {
	// a tag follows the last ':' after the last '/' (a registry port is not one)
	slash := image.last_index('/') or { -1 }
	colon := image.last_index(':') or { -1 }
	if colon > slash {
		return image[..colon], image[colon + 1..]
	}
	return image, ''
}

// store_operator_observe — the round's inputs to store_operator_step, and the
// StatefulSet the effects act on
pub fn store_operator_observe(cluster_json string, sts_json string, pods_json string, status map[string]OpNodeStatus, groups []string, now_ms i64, mut st OpRoundState) !(OpCluster, OpObserved, OpK8s) {
	c := op_json_obj(cluster_json, 'CxStoreCluster')!
	nodes_v := op_path(c, 'spec.nodes') or {
		return error('E_OPERATOR: the CxStoreCluster has no spec.nodes')
	}
	spec := OpCluster{
		version:     op_str(c, 'spec.version')
		nodes:       nodes_v.int()
		cert_serial: op_str(c, 'spec.certSerial')
	}
	s := op_json_obj(sts_json, 'StatefulSet')!
	name := op_str(s, 'metadata.name')
	if name == '' {
		return error('E_OPERATOR: the StatefulSet has no metadata.name')
	}
	repl := (op_path(s, 'spec.replicas') or { json2.Any(0) }).int()
	image, tag := op_image_split(op_str(s, 'spec.template.spec.containers.0.image'))
	k := OpK8s{
		namespace:   op_str(s, 'metadata.namespace')
		statefulset: name
		replicas:    repl
		image:       image
		version:     tag
		groups:      groups
	}
	p := op_json_obj(pods_json, 'Pod list')!
	mut pods := map[string]map[string]json2.Any{}
	if items := op_path(p, 'items') {
		if arr := op_arr(items) {
			for it in arr {
				if pm := op_map(it) {
					pods[op_str(pm, 'metadata.name')] = pm.clone()
				}
			}
		}
	}
	mut out := []OpNode{}
	mut under := 0
	for _, ns in status {
		under += ns.under_replicated
	}
	for ord in 0 .. repl {
		pn := '${name}-${ord}'
		mut ready := false
		mut version := ''
		mut uid := ''
		if pm := pods[pn] {
			uid = op_str(pm, 'metadata.uid')
			_, version = op_image_split(op_str(pm, 'spec.containers.0.image'))
			if conds := op_path(pm, 'status.conditions') {
				if carr := op_arr(conds) {
					for cv in carr {
						if cm := op_map(cv) {
							if op_str(cm, 'type') == 'Ready' && op_str(cm, 'status') == 'True'
								&& op_str(pm, 'metadata.deletionTimestamp') == '' {
								ready = true
							}
						}
					}
				}
			}
		}
		mut gone := i64(0)
		if ready {
			st.gone_since.delete(pn)
			st.gone_uid.delete(pn)
		} else if since := st.gone_since[pn] {
			if uid != '' && uid != st.gone_uid[pn] {
				// a new Pod on the name: gone from now
				st.gone_since[pn] = now_ms
				st.gone_uid[pn] = uid
			} else {
				gone = now_ms - since
			}
		} else {
			st.gone_since[pn] = now_ms
			st.gone_uid[pn] = uid
		}
		ns := status[pn] or { OpNodeStatus{} }
		out << OpNode{
			name:           pn
			version:        version
			ready:          ready
			caught_up:      ns.caught_up
			cert_serial:    ns.cert_serial
			leases:         ns.leases
			gone_ms:        gone
			decommissioned: ns.decommissioned
			reloading:      ns.reloading
		}
	}
	return spec, OpObserved{
		nodes:            out
		under_replicated: under
	}, k
}
