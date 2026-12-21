module store

// store_operator.v — the cx store operator's reconciler (cx-private#2036 row
// O3, slice S7 piece 3; the design §4.10, cx-private#784
// issuecomment-6171102024). A pure step over (the CxStoreCluster spec, the
// observed nodes) -> the next actions. No Kubernetes, no clock, no I/O: the
// run loop (piece 4) reads the resources and Pod status, calls this, and
// turns each OpAction into a placement entry or a Pod action. Calling it
// again on an unchanged observation yields the same actions (idempotent), and
// a steady cluster yields none.
//
// The invariant every branch keeps: at most one node is out of service
// (lost, drained, restarted, decommissioned, reloading, catching up) at a
// time, so an RF3 group keeps its quorum. A node is touched again only once
// it reports ready and caught up.

// op_min_nodes — the floor: an RF3 group needs three voters for a quorum
// that survives one node out of service.
pub const op_min_nodes = 3

// OpCluster — the CxStoreCluster resource's spec.
pub struct OpCluster {
pub:
	version     string // the cx store version every node runs
	nodes       int    // the node count
	cert_serial string // the serial of the certificate every node serves
}

// OpNode — one node as observed (its Pod plus its own status report).
pub struct OpNode {
pub:
	name           string // the StatefulSet ordinal name, e.g. n1 or cx-store-0
	version        string
	ready          bool // the Pod is ready and the node serves
	caught_up      bool // the node's replicas are at the group's commit index
	cert_serial    string
	leases         int  // group leases the node still holds
	gone_ms        i64  // how long the Pod has been gone (0 = not gone)
	decommissioned bool // its decommission entry is in cx:placement
	reloading      bool // a certificate reload is in flight on it
}

// OpObserved — what the run loop saw this round.
pub struct OpObserved {
pub:
	nodes            []OpNode
	grace_ms         i64 // a gone Pod is waited on this long before it is decommissioned
	under_replicated int // ranges below their replication factor
}

// OpAction — one step for the run loop. kind is one of: join, drain,
// restart, decommission, rereplicate, rotate-cert, refuse. node is empty for
// rereplicate and refuse; why carries refuse's reason.
pub struct OpAction {
pub:
	kind string
	node string
	why  string
	// a decommission of a lost node (its Pod gone past the grace): its Pod is
	// force-deleted, since the node's kubelet will never confirm a delete
	// (cx-private#2036 kind5j: Terminating for good)
	lost bool
}

// store_operator_step — the next actions for `spec` given `obs`. Order:
// refuse an unsafe spec; a lost node (wait out the grace, then decommission
// it); wait while any node is out of service; restore the replication factor
// and the spec's count (rereplicate, join); scale down (drain, then
// decommission, the highest ordinal); upgrade (drain, then restart); rotate
// the certificate (a reload, no restart). Each branch touches one node.
pub fn store_operator_step(spec OpCluster, obs OpObserved) []OpAction {
	if spec.nodes < op_min_nodes {
		return [
			OpAction{
				kind: 'refuse'
				why:  'spec asks for ${spec.nodes} nodes; the floor is ${op_min_nodes} (an RF3 group keeps its quorum only with ${op_min_nodes} voters)'
			},
		]
	}
	// a pod of the StatefulSet serving an identity that left (its volume kept
	// a decommissioned node's: cx-private#2036 kind5h, cxs-3 re-joined as node
	// 4): recycle it (its PVC and Pod out, so the ordinal comes back fresh)
	// rather than join another ordinal around it (a lost one that left is
	// past this: its pod is gone and the branches below restore the count)
	for n in obs.nodes {
		if n.decommissioned && n.ready {
			return [OpAction{
				kind: 'decommission'
				node: n.name
			}]
		}
	}
	mut live := obs.nodes.filter(!it.decommissioned)
	live.sort_with_compare(op_node_cmp)
	// a lost node: inside the grace, wait (it may come back); past it, decommission
	for n in live {
		if !n.ready && n.gone_ms > 0 {
			if n.gone_ms <= obs.grace_ms {
				return []
			}
			return [OpAction{
				kind: 'decommission'
				node: n.name
				lost: true
			}]
		}
	}
	// a node out of service (restarting, catching up, reloading): touch nothing else
	for n in live {
		if !n.ready || !n.caught_up || n.reloading {
			return []
		}
	}
	mut acts := []OpAction{}
	if obs.under_replicated > 0 {
		acts << OpAction{
			kind: 'rereplicate'
		}
	}
	if live.len < spec.nodes {
		acts << OpAction{
			kind: 'join'
			node: op_join_name(obs.nodes)
		}
		return acts
	}
	if acts.len > 0 {
		return acts
	}
	if live.len > spec.nodes {
		n := live.last()
		return [
			OpAction{
				kind: if n.leases > 0 { 'drain' } else { 'decommission' }
				node: n.name
			},
		]
	}
	for n in live {
		if n.version != spec.version {
			return [
				OpAction{
					kind: if n.leases > 0 { 'drain' } else { 'restart' }
					node: n.name
				},
			]
		}
	}
	for n in live {
		if n.cert_serial != spec.cert_serial {
			return [OpAction{
				kind: 'rotate-cert'
				node: n.name
			}]
		}
	}
	return []
}

// op_name_split — a node name's prefix and its trailing ordinal (-1 when it has none).
fn op_name_split(name string) (string, int) {
	mut i := name.len
	for i > 0 && name[i - 1].is_digit() {
		i--
	}
	if i == name.len {
		return name, -1
	}
	return name[..i], name[i..].int()
}

fn op_node_cmp(a &OpNode, b &OpNode) int {
	pa, oa := op_name_split(a.name)
	pb, ob := op_name_split(b.name)
	if pa != pb {
		return if pa < pb { -1 } else { 1 }
	}
	if oa != ob {
		return if oa < ob { -1 } else { 1 }
	}
	return 0
}

// op_join_name — the node a join brings in: a decommissioned ordinal still in
// the StatefulSet's range whose Pod is not serving (a lost node below the
// top: its Pod and PVC were deleted, so the StatefulSet recreates the ordinal
// as a fresh node, cx-private#2036 kind5j), else the next ordinal
fn op_join_name(nodes []OpNode) string {
	mut back := nodes.filter(it.decommissioned && !it.ready)
	if back.len > 0 {
		back.sort_with_compare(op_node_cmp)
		return back[0].name
	}
	return op_next_name(nodes)
}

// op_next_name — the next ordinal after every node ever seen (decommissioned
// ones included, so a name is never reused), with the first node's prefix.
fn op_next_name(nodes []OpNode) string {
	mut prefix := 'n'
	mut top := 0
	for i, n in nodes {
		p, o := op_name_split(n.name)
		if i == 0 {
			prefix = p
			top = o
		}
		if o > top {
			top = o
		}
	}
	return '${prefix}${top + 1}'
}

// ── the run loop's effects (slice S7 piece 4, the pure part) ──
// What each OpAction becomes on a CxStoreCluster served by the Helm chart's
// self-joining StatefulSet (pod <statefulset>-<ordinal>). The run loop
// applies k8s effects over cx's own HTTP client (D5 (a)) and store effects
// through a cx-store+xsp handle; this part decides which.

// OpK8s — the StatefulSet serving the cluster, as the run loop read it
pub struct OpK8s {
pub:
	namespace   string
	statefulset string
	replicas    int
	image       string // the repository; the tag is the version
	version     string // the template's current tag
	groups      []string
}

// OpEffect — one call: kind k8s (verb, path, JSON body), store (verb plus
// arguments in body), or status (the CxStoreCluster's condition)
pub struct OpEffect {
pub:
	kind string
	verb string
	path string
	body string
	// a PATCH body's Content-Type; empty = application/merge-patch+json
	ctype string
}

pub fn (e OpEffect) text() string {
	return match e.kind {
		'k8s' {
			'k8s ${e.verb} ${e.path}${if e.body == '' {
				''
			} else {
				' ' + e.body
			}}'
		}
		'store' {
			'store ${e.verb}${if e.body == '' {
				''
			} else {
				' ' + e.body
			}}'
		}
		else {
			'${e.kind} ${e.body}'
		}
	}
}

fn op_k8s_scale(k OpK8s, n int) OpEffect {
	return OpEffect{
		kind: 'k8s'
		verb: 'PATCH'
		path: '/apis/apps/v1/namespaces/${k.namespace}/statefulsets/${k.statefulset}/scale'
		body: '{"spec":{"replicas":${n}}}'
	}
}

fn op_k8s_delete(k OpK8s, what string, name string) OpEffect {
	return OpEffect{
		kind: 'k8s'
		verb: 'DELETE'
		path: '/api/v1/namespaces/${k.namespace}/${what}/${name}'
	}
}

// op_k8s_force_delete_pod — a Pod on a lost node: its kubelet never confirms a
// graceful delete (cx-private#2036 kind5j: Terminating for good), so it goes
// at once and the StatefulSet can make the ordinal again
fn op_k8s_force_delete_pod(k OpK8s, name string) OpEffect {
	return OpEffect{
		kind: 'k8s'
		verb: 'DELETE'
		path: '/api/v1/namespaces/${k.namespace}/pods/${name}?gracePeriodSeconds=0'
	}
}

// store_operator_effects — the calls one action takes
pub fn store_operator_effects(a OpAction, k OpK8s) []OpEffect {
	_, ord := op_name_split(a.node)
	groups := k.groups.join(' ')
	match a.kind {
		'join' {
			// the new pod self-joins; a lost ordinal the StatefulSet recreates itself
			return if ord >= k.replicas { [op_k8s_scale(k, ord + 1)] } else { []OpEffect{} }
		}
		'drain' {
			return [
				OpEffect{
					kind: 'store'
					verb: 'drain'
					body: '${a.node} ${groups}'
				},
			]
		}
		'restart' {
			return [op_k8s_delete(k, 'pods', a.node)]
		}
		'decommission' {
			mut out := [
				OpEffect{
					kind: 'store'
					verb: 'leave'
					body: '${a.node} ${groups}'
				},
			]
			if ord == k.replicas - 1 {
				out << op_k8s_scale(k, ord)
				// its volume too (cx-private#2036 kind5h): a later scale-up to
				// this ordinal starts a fresh node, never the one that left
				out << op_k8s_delete(k, 'persistentvolumeclaims', 'data-${a.node}')
				if a.lost {
					out << op_k8s_force_delete_pod(k, a.node)
				}
			} else {
				// a lost node below the top: its ordinal comes back as a fresh node
				out << op_k8s_delete(k, 'persistentvolumeclaims', 'data-${a.node}')
				out << if a.lost {
					op_k8s_force_delete_pod(k, a.node)
				} else {
					op_k8s_delete(k, 'pods', a.node)
				}
			}
			return out
		}
		'rereplicate' {
			return [
				OpEffect{
					kind: 'store'
					verb: 'rebalance'
					body: 'rereplicate ${groups}'
				},
			]
		}
		'rotate-cert' {
			return [
				OpEffect{
					kind: 'store'
					verb: 'config-reload'
					body: a.node
				},
			]
		}
		'refuse' {
			return [
				OpEffect{
					kind: 'status'
					body: '{"type":"Refused","status":"True","message":"${a.why.replace('"', "'")}"}'
				},
			]
		}
		else {
			return []OpEffect{}
		}
	}
}

const op_k8s_strategic = 'application/strategic-merge-patch+json'

// store_operator_image_effect — the StatefulSet's template moved to the
// spec's version (updateStrategy OnDelete: no Pod restarts until the
// reconciler's restart steps); none when it is there
pub fn store_operator_image_effect(spec OpCluster, k OpK8s) ?OpEffect {
	if spec.version == k.version {
		return none
	}
	return OpEffect{
		kind: 'k8s'
		verb: 'PATCH'
		// strategic (cx-platform-store#85): the API server merges the
		// containers list by name, so only the image moves; a merge patch
		// (RFC 7386) replaces the list whole and drops the container's
		// command, args, env and mounts
		ctype: op_k8s_strategic
		path:  '/apis/apps/v1/namespaces/${k.namespace}/statefulsets/${k.statefulset}'
		body:  '{"spec":{"updateStrategy":{"type":"OnDelete"},"template":{"spec":{"containers":[{"name":"cx-store","image":"${k.image}:${spec.version}"}]}}}}'
	}
}
