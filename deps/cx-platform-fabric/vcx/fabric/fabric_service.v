@[has_globals]
module fabric

import store
import identity {
	// cx-platform-identity, split to vcx/identity/ (module identity): fabric pins it (RULED: RS-24)
	session_kv,
}
import cxnet
import code {
	BusPattern,
	NetHandle,
	arg_bytes,
	arg_string,
	bus_attr,
	bus_attr_bool,
	bus_attr_int,
	bus_compile_pattern,
	bus_empty,
	bus_int,
	bus_null,
	bus_str,
	bus_topic_of,
	bytes_node,
	crypto_random_octets,
	crypto_string_node,
	did_key_bytes,
	el_attr_str,
	err_code_of,
	err_summary,
	is_err_value,
	mk_attr,
	mk_err,
	mk_err_attrs,
	net_arm_read_deadline,
	net_close_id,
	net_h_read_step,
	net_h_write,
	net_handle_id,
	net_mut_handle,
	net_read_line_buf,
	render_canonical,
	x25519_clamp,
	x25519_scalar_base_mult,
	xsp_decode_at,
	xsp_encode_one,
	xsp_payload_value,
	xsp_auth_child
xsp_auth_child_text,
	xsp_bin_frame_bytes
xsp_text_frame_bytes
xsp_m3_tenant,
	xsp_frame_octets,
	xsp_type_code_of,
}
import xsp {
	xsp_auth_stdlib_builtin,
	xsp_auth_ct_eq,
}

import cx
import os
import sync
import sync.stdatomic
import net
import time
import crypto.ed25519
import encoding.hex

// fabric_service.v — the cx-fabric SERVED tier (spec/03-approved/xap/fabric.md
// §13/§19.2/§19.3/§19.6; issue #531 P1): the `cx fabric-serve` daemon that
// mounts named fabrics, accepts XSP attaches, sequences durable publishes,
// pushes delivery, fans out transient traffic, and hosts consumer-group
// assignment.
//
// The wire is RAW XSP FRAMES OVER TCP/TLS (xsp.md §2) — not HTTP: fabric is
// XSP's first consumer larger than xap coordination (spec §11), and HTTP/SSE
// reach arrives as the P3 edge ADAPTER (§19.7), never as the core protocol.
//   attach    stream-0 `request` frames carrying the XSP-AUTH M1/M3 payloads;
//             the server replies M2/M4 as stream-0 `reply` frames. M1→M2 is
//             xsp-auth-challenge under the daemon's [identity]; M3→M4 is
//             [$session:attach-xsp] verbatim (the full §4 verification — no
//             second implementation), with require-mutual / anonymous-floor
//             from [policy]. The M3 [attach [tenant …]] selects the mount —
//             tenant is the leading structural partition (§19.4).
//   requests  `request` frames whose payload is one verb element; the reply
//             echoes the request's stream-id:
//               [publish stream="S" [event E] [attribution …]?] → [receipt …]
//               [subscribe stream="S" group="G"? from=N? [pattern P]]
//                                                        → [fabric-sub …]
//               [observe stream="S" [pattern P]]         → [fabric-sub …]
//               [subscribe channel="C" [pattern P]]      → [fabric-sub …]
//               [ack sub=K seq=N]                        → null
//               [emit channel="C" [value V]]             → null
//               [read channel="C"]                       → value | () absence
//             `ping` frames answer `pong`; `error` frames carry refusals.
//   push      the served tier's delivery (§19.1): matching [entry …] elements
//             arrive as `event` frames whose stream-id is the subscription id;
//             transient fan-out arrives as [channel-value channel=… [V]].
//
// Authorization is spec §11 verbatim: three independently grantable actions —
// observe / publish / consume — per stream/channel scope, deny-by-default,
// configured per principal DID; the committing actor of a served publish is
// the channel's SESSION principal (a claimed frame principal must match it,
// the §4.8 demotion rule), never a client-supplied attribution field.
//
// Backpressure is the §19.2 interim contract: grouped durable subscriptions
// get a BOUNDED PENDING WINDOW (default 64 pushed-unacked events) — at the
// bound the server stops pushing and the consumer catches up from the journal
// by offset on its next ack (the log is the buffer; a slow consumer never
// blocks a publisher). Group assignment is §19.3: sticky exclusive per
// (tenant, stream, group); failover on connection death or a missed liveness
// window (any inbound frame refreshes liveness — an idle standby-shadowed
// consumer heartbeats with `ping`); the successor resumes from the last
// COMMITTED offset, so the redelivery window is exactly the uncommitted tail.
//
// Sequencing (§10): every state mutation — journal appends included —
// serializes under one server mutex: the fabric-serve node IS the sequencer
// for the streams it mounts. Socket writes never happen under that lock: each
// connection has an outbound frame queue drained by its own writer thread, so
// a wedged consumer socket wedges only itself (its queue fills and the
// connection is closed as dead).
//
// Predicate-fn subscription patterns are an EMBEDDED-tier form: a fn value has
// no data-bin encoding, so it cannot arrive on the wire — remote subscriptions
// carry the three data forms (topic atom / terminal-.* glob / head name), and
// anything else refuses as an invalid pattern at bus_compile_pattern, exactly
// as in-proc.
//
// Operational posture rides the store-serve plumbing wholesale (§19.6):
// attr-exact-validated CX config, svc_listen/svc_listen_tls listeners,
// ServiceState readiness + svc_install_shutdown_signals drain, and an
// unauthenticated health/ready HTTP listener probe-compatible with
// `cx store-health`.

// ── #617 wire-latency tracing ─────────────────────────────────────────────
// CX_FABRIC_TRACE=1 prints one [fab-trace …] line per instrumented wire step
// to stderr: the daemon's publish-batch handler split, per-frame socket
// writes, dispatch lock-waits, and (client side, stdlib_fabric_remote.v) the
// request-turn encode/write/reply-wait split. wall-us stamps are
// CLOCK_REALTIME µs so a same-host client/daemon pair correlates across
// processes. Diagnostic only — one cached env read, zero cost when unset.
// The on/off switch (fab_trace_on) is the store's now, in store_tracing.v: the
// store instruments its own journal and cxpack steps with it and may not import
// fabric (RS-24, owner D34a). The wall-clock stamp below stays fabric's.

fn fab_trace_wall_us() i64 {
	return time.now().unix_nano() / 1000
}

// ── error band (continues stdlib_fabric.v's CXER4920–4949) ────────────────
const fab_err_denied = 'cx-err:CXER4925' // E_FABRIC_DENIED (missing observe/publish/consume grant)
const fab_err_wire = 'cx-err:CXER4926' // E_FABRIC_WIRE (malformed request on an established channel)
const fab_err_tenant = 'cx-err:CXER4927' // E_FABRIC_TENANT (attach tenant matches no mount)
const fab_err_attach = 'cx-err:CXER4928' // E_FABRIC_ATTACH (handshake state: prove without hello, attach twice, verb before attach)
const fab_err_config = 'cx-err:CXER4929' // E_FABRIC_CONFIG (boot-time config refusal)
const fab_err_rotating = 'cx-err:CXER4935' // E_FABRIC_ROTATING (#640: mount mid-rotation — publish refused, retry after [rotated])
const fab_err_rotate_blocked = 'cx-err:CXER4936' // E_FABRIC_ROTATE_BLOCKED (#640: a group's committed offset is below a boundary — sealing would strand its uncommitted tail)

// ── configuration (attr-exact validated, the store-serve idiom) ───────────

pub struct FabricMount {
pub:
	name      string
	store_url string
	tenant    string
	hash_algo string // '' = journal default (sha256)
	// the CLIENT identity the mount's journal presents to a served store
	// (cx-store+xsp://, no URL userinfo — cx-private#1098): the DID and the
	// env var naming its Ed25519 seed hex, both or neither.
	xsp_did      string
	xsp_seed_env string
	// §10.1 (cx-platform-fabric#5): a placement mount opens its journal with
	// {placement: true} over a cx-store+xsp:// store — each stream sequenced
	// by the leaseholder of the group its slot routes to; `voters` (space-
	// separated xsp:// URLs) are the daemons the journal tries in turn
	placement bool
	voters    string
}

pub struct FabricGrant {
pub:
	action string // observe | publish | consume | rotate
	scope  string // stream/channel name, or '*'
}

// FabricRetention is ONE per-stream retention policy (#636): the hot window
// the daemon keeps live, and what happens to what falls out of it. Policy
// DRIVES the #640 rotation mechanism — it adds no new log surgery.
//
//   [retention sweep-ms=60000
//     [stream name="jobs"   hot=100000 archive="file:///var/cx/archive"]
//     [stream name="*"      hot=500000 archive="none"]
//     [stream name="ledger" hot=100000 archive="file:///var/cx/archive" hold=true]]
//
// `hot` is the entry count each stream keeps live (the sizing dial —
// bench/xap/SIZING.md §1). `archive`: a store URL the sealed predecessor is
// preserved under, or "none" to drop it (the chain ANCHOR is retained in the
// segment index either way — nothing is ever silently lost). `hold=true` is
// the legal hold: it suspends archival AND truncation for that stream, so
// the sweeper never rotates it.
pub struct FabricRetention {
pub:
	stream  string // stream name, or '*' (the default policy)
	hot     int    // hot-window entry count (0 = no policy)
	archive string // archive store URL, or 'none'
	hold    bool   // legal hold: suspend rotation for this stream
}

pub struct FabricServiceConfig {
pub mut:
	bind               string
	health             string // '' = no health listener
	tls                ?store.TlsConfig
	identity_did       string
	identity_seed      []u8
	mutual             bool = true
	floor              string // 'floor:<name>' under [policy mode=floor], else ''
	pending_window     int = 64
	liveness_ms        i64 = 30000
	max_frame_bytes    i64 = 16777216
	handshake_ms       i64 = 10000
	drain_ms           i64 = 5000
	request_timeout_ms i64 = 30000 // §12.1 pending-call expiry
	mounts             []FabricMount
	grants             map[string][]FabricGrant // principal (DID or floor:<name>) → grants
	// #636 retention policy: per-stream hot windows + archive disposition,
	// evaluated by the retention sweeper every `retention_sweep_ms`
	// (0 = policy present but sweeping disabled → operator-driven [rotate]).
	retention          []FabricRetention
	retention_sweep_ms i64 = 60000
	// [store config="<path>"]: this node's store daemon runs inside the
	// fabric-serve process — the store-serve verb on that config, on a
	// thread of its own — so a node is one process (fabric.md §10.1, one
	// process a node; cx-platform-fabric#5 peak memory). '' = none.
	store_config string
}

const fs_cfg_sections = {
	'bind':       ['addr']
	'health':     ['addr']
	'tls':        ['cert', 'key', 'ca']
	'identity':   ['did', 'seed-env']
	'policy':     ['mode', 'floor']
	'limits':     ['pending-window', 'liveness-ms', 'max-frame-bytes', 'handshake-ms',
		'request-timeout-ms']
	'timeouts':   ['drain-ms']
	'retention':  ['sweep-ms']
	'store':      ['config']
	'fabrics':    []string{}
	'principals': []string{}
	'anonymous':  []string{}
}

const fs_grant_actions = ['observe', 'publish', 'consume', 'rotate']

fn fs_cfg_err(msg string) string {
	return '${fab_err_config}: ${msg}'
}

// fs_check_attrs is the attr-EXACT gate (store-serve #203.2 posture): an
// unknown attribute in a known section fails the boot, never silently drops.
fn fs_check_attrs(e cx.Element, allowed []string) ! {
	for a in e.attrs {
		if a.name !in allowed {
			return error(fs_cfg_err('unknown attribute `${a.name}` in [${e.name}] (known: ${allowed.join(', ')})'))
		}
	}
}

fn fs_parse_grants(parent cx.Element, who string) ![]FabricGrant {
	mut out := []FabricGrant{}
	for g in store.svc_child_elements(parent) {
		if g.name != 'grant' {
			return error(fs_cfg_err('[${parent.name}] takes only [grant …] children, got [${g.name}]'))
		}
		fs_check_attrs(g, ['action', 'scope'])!
		action := g.attr('action')
		scope := g.attr('scope')
		if action !in fs_grant_actions {
			return error(fs_cfg_err('grant action must be observe|publish|consume|rotate (${who} has "${action}")'))
		}
		if scope == '' {
			return error(fs_cfg_err('grant needs a scope= (stream/channel name, or "*") on ${who}'))
		}
		out << FabricGrant{
			action: action
			scope:  scope
		}
	}
	if out.len == 0 {
		return error(fs_cfg_err('${who} declares no [grant …] rows (deny-by-default needs explicit grants)'))
	}
	return out
}

// parse_fabric_service_config parses + validates a `fabric.service.cx`
// document. Any defect — including an [identity] seed that does not re-derive
// the declared DID — is a boot refusal, never a latent runtime denial.
pub fn parse_fabric_service_config(src string) !FabricServiceConfig {
	doc := cx.parse(src) or { return error(fs_cfg_err('unparseable config: ${err.msg()}')) }
	if doc.elements.len == 0 {
		return error(fs_cfg_err('empty config document'))
	}
	root_node := doc.elements[0]
	if !root_node.is_element() {
		return error(fs_cfg_err('config root must be `[fabric-service …]`'))
	}
	root := root_node.element()
	if root.name != 'fabric-service' {
		return error(fs_cfg_err('config root must be `[fabric-service …]`, got `[${root.name}]`'))
	}
	mut cfg := FabricServiceConfig{}
	mut saw_identity := false
	for child in store.svc_child_elements(root) {
		allowed := fs_cfg_sections[child.name] or {
			return error(fs_cfg_err('unknown config section `[${child.name}]`'))
		}
		fs_check_attrs(child, allowed)!
		match child.name {
			'bind' {
				cfg.bind = child.attr('addr')
			}
			'health' {
				cfg.health = child.attr('addr')
				if cfg.health == '' {
					return error(fs_cfg_err('[health] requires addr='))
				}
			}
			'tls' {
				cert := store.svc_resolve_env(child.attr('cert'))!
				key := store.svc_resolve_env(child.attr('key'))!
				if cert == '' || key == '' {
					return error(fs_cfg_err('[tls] requires both cert= and key='))
				}
				ca := if child.attr('ca') != '' { store.svc_resolve_env(child.attr('ca'))! } else { '' }
				cfg.tls = store.TlsConfig{
					cert: cert
					key:  key
					ca:   ca
				}
			}
			'identity' {
				did := child.attr('did')
				seed_env := child.attr('seed-env')
				if did == '' || seed_env == '' {
					return error(fs_cfg_err('[identity] needs both did= and seed-env= — there is no anonymous responder (N-IDENT-2)'))
				}
				seed_hex := os.getenv(seed_env)
				if seed_hex == '' {
					return error(fs_cfg_err('[identity] seed-env "${seed_env}" is unset'))
				}
				seed := hex.decode(seed_hex) or {
					return error(fs_cfg_err('[identity] seed-env "${seed_env}" is not hex: ${err.msg()}'))
				}
				if seed.len != 32 {
					return error(fs_cfg_err('[identity] seed must be a 32-byte Ed25519 seed (got ${seed.len} bytes)'))
				}
				declared := did_key_bytes(did) or {
					return error(fs_cfg_err('[identity] did "${did}" is not offline-resolvable (did:key/did:peer:0 in v1)'))
				}
				priv := ed25519.new_key_from_seed(seed)
				derived := []u8(priv.public_key())
				if !xsp_auth_ct_eq(declared, derived) {
					return error(fs_cfg_err('[identity] seed-env "${seed_env}" does not derive did "${did}"'))
				}
				cfg.identity_did = did
				cfg.identity_seed = seed
				saw_identity = true
			}
			'policy' {
				mode := child.attr('mode')
				match mode {
					'', 'mutual' {}
					'floor' {
						fname := child.attr('floor')
						if fname == '' {
							return error(fs_cfg_err('[policy mode=floor] needs floor='))
						}
						cfg.mutual = false
						// host-constructed prefix, so the floor never collides
						// with a real DID principal (the xap host-auth shape).
						cfg.floor = 'floor:${fname}'
					}
					else {
						return error(fs_cfg_err('[policy] unknown mode "${mode}" (mutual|floor)'))
					}
				}
			}
			'limits' {
				if child.has_attr('pending-window') {
					w := int(store.svc_int(child.attr_val('pending-window') or { cx.sv_of(i64(64)) }))
					if w < 1 {
						return error(fs_cfg_err('[limits pending-window] must be ≥ 1'))
					}
					cfg.pending_window = w
				}
				if child.has_attr('liveness-ms') {
					lv := store.svc_int(child.attr_val('liveness-ms') or { cx.sv_of(i64(30000)) })
					if lv < 1 {
						return error(fs_cfg_err('[limits liveness-ms] must be ≥ 1'))
					}
					cfg.liveness_ms = lv
				}
				if child.has_attr('max-frame-bytes') {
					mb := store.svc_int(child.attr_val('max-frame-bytes') or {
						cx.sv_of(i64(16777216))
					})
					if mb < 1024 {
						return error(fs_cfg_err('[limits max-frame-bytes] must be ≥ 1024'))
					}
					cfg.max_frame_bytes = mb
				}
				if child.has_attr('handshake-ms') {
					hs := store.svc_int(child.attr_val('handshake-ms') or { cx.sv_of(i64(10000)) })
					if hs < 1 {
						return error(fs_cfg_err('[limits handshake-ms] must be ≥ 1'))
					}
					cfg.handshake_ms = hs
				}
				if child.has_attr('request-timeout-ms') {
					rt := store.svc_int(child.attr_val('request-timeout-ms') or {
						cx.sv_of(i64(30000))
					})
					if rt < 1 {
						return error(fs_cfg_err('[limits request-timeout-ms] must be ≥ 1'))
					}
					cfg.request_timeout_ms = rt
				}
			}
			'timeouts' {
				if child.has_attr('drain-ms') {
					dm := store.svc_int(child.attr_val('drain-ms') or { cx.sv_of(i64(5000)) })
					if dm < 0 {
						return error(fs_cfg_err('[timeouts drain-ms] must be ≥ 0'))
					}
					cfg.drain_ms = dm
				}
			}
			'store' {
				cfg.store_config = child.attr('config')
				if cfg.store_config == '' {
					return error(fs_cfg_err('[store] requires config='))
				}
			}
			'retention' {
				// #636: per-stream hot windows + archive disposition. Policy
				// drives the #640 rotation mechanism; it adds no log surgery.
				if child.has_attr('sweep-ms') {
					sm := store.svc_int(child.attr_val('sweep-ms') or { cx.sv_of(i64(60000)) })
					if sm < 0 {
						return error(fs_cfg_err('[retention sweep-ms] must be ≥ 0 (0 disables sweeping — operator-driven [rotate] only)'))
					}
					cfg.retention_sweep_ms = sm
				}
				for r in store.svc_child_elements(child) {
					if r.name != 'stream' {
						return error(fs_cfg_err('[retention] takes only [stream …] children'))
					}
					fs_check_attrs(r, ['name', 'hot', 'archive', 'hold'])!
					sname := r.attr('name')
					if sname == '' {
						return error(fs_cfg_err('[retention [stream]] needs name= (a stream name, or "*" for the default policy)'))
					}
					hot := int(store.svc_int(r.attr_val('hot') or { cx.sv_of(i64(0)) }))
					if hot < 0 {
						return error(fs_cfg_err('[retention [stream name="${sname}"]] hot= must be ≥ 0'))
					}
					archive := r.attr('archive')
					if archive != '' && archive != 'none' && !archive.contains('://') {
						return error(fs_cfg_err('[retention [stream name="${sname}"]] archive= must be a store URL or "none" (got "${archive}")'))
					}
					hold := r.attr('hold') == 'true'
					if hot == 0 && !hold {
						return error(fs_cfg_err('[retention [stream name="${sname}"]] needs hot= (the live entry window) unless hold=true'))
					}
					for prev in cfg.retention {
						if prev.stream == sname {
							return error(fs_cfg_err('duplicate [retention [stream name="${sname}"]]'))
						}
					}
					cfg.retention << FabricRetention{
						stream:  sname
						hot:     hot
						archive: archive
						hold:    hold
					}
				}
			}
			'fabrics' {
				for m in store.svc_child_elements(child) {
					if m.name != 'fabric' {
						return error(fs_cfg_err('[fabrics] takes only [fabric …] children'))
					}
					fs_check_attrs(m, ['name', 'store', 'tenant', 'hash-algo', 'xsp-did',
						'xsp-seed-env', 'placement', 'voters'])!
					name := m.attr('name')
					url := m.attr('store')
					tenant := m.attr('tenant')
					if name == '' || url == '' || tenant == '' {
						return error(fs_cfg_err('[fabric] needs name=, store=, tenant='))
					}
					for prev in cfg.mounts {
						if prev.tenant == tenant {
							return error(fs_cfg_err('two mounts share tenant "${tenant}" — tenant is the structural partition and routes the attach (§19.4)'))
						}
					}
					xdid := m.attr('xsp-did')
					xseed := m.attr('xsp-seed-env')
					if (xdid == '') != (xseed == '') {
						return error(fs_cfg_err('[fabric name="${name}"] client identity needs BOTH xsp-did= and xsp-seed-env= (got one)'))
					}
					pl := m.attr('placement')
					if pl !in ['', 'true', 'false'] {
						return error(fs_cfg_err('[fabric name="${name}"] placement= is true or false (got "${pl}")'))
					}
					placed := pl == 'true'
					if placed && !url.starts_with('cx-store+xsp://') {
						return error(fs_cfg_err('[fabric name="${name}"] placement=true needs a cx-store+xsp:// store (the store\'s replication groups sequence its streams, §10.1)'))
					}
					if placed && xdid == '' {
						return error(fs_cfg_err('[fabric name="${name}"] placement=true needs the mount\'s client identity, xsp-did= and xsp-seed-env='))
					}
					voters := m.attr('voters')
					if voters != '' && !placed {
						return error(fs_cfg_err('[fabric name="${name}"] voters= rides placement=true only'))
					}
					cfg.mounts << FabricMount{
						name:         name
						store_url:    url
						tenant:       tenant
						hash_algo:    m.attr('hash-algo')
						xsp_did:      xdid
						xsp_seed_env: xseed
						placement:    placed
						voters:       voters
					}
				}
			}
			'principals' {
				for p in store.svc_child_elements(child) {
					if p.name != 'principal' {
						return error(fs_cfg_err('[principals] takes only [principal …] children'))
					}
					fs_check_attrs(p, ['did'])!
					pdid := p.attr('did')
					if pdid == '' {
						return error(fs_cfg_err('[principal] needs did='))
					}
					if pdid in cfg.grants {
						return error(fs_cfg_err('duplicate [principal did="${pdid}"]'))
					}
					cfg.grants[pdid] = fs_parse_grants(p, 'principal ${pdid}')!
				}
			}
			'anonymous' {
				// grants of the anonymous-floor principal; only meaningful with
				// [policy mode=floor] — cross-checked below.
				cfg.grants['__anonymous__'] = fs_parse_grants(child, '[anonymous]')!
			}
			else {
				return error(fs_cfg_err('unknown config section `[${child.name}]`'))
			}
		}
	}
	if cfg.bind == '' {
		return error(fs_cfg_err('[bind addr=…] is required'))
	}
	if !saw_identity {
		return error(fs_cfg_err('[identity did=… seed-env=…] is required'))
	}
	if cfg.mounts.len == 0 {
		return error(fs_cfg_err('[fabrics] must mount at least one [fabric …]'))
	}
	if cfg.retention.len > 0 {
		for m in cfg.mounts {
			if m.placement {
				// §10.1: retention rotates a mount's store, which a placement
				// mount does not own; its streams name every mount's
				return error(fs_cfg_err('[retention] cannot ride a config with a placement mount ([fabric name="${m.name}" placement=true], §10.1)'))
			}
		}
	}
	if anon := cfg.grants['__anonymous__'] {
		if cfg.floor == '' {
			return error(fs_cfg_err('[anonymous] grants need [policy mode=floor] (mutual policy refuses anonymous attach)'))
		}
		cfg.grants[cfg.floor] = anon
		cfg.grants.delete('__anonymous__')
	}
	return cfg
}

// fs_now_ms — the wall clock in milliseconds since the epoch, for the
// liveness, handshake and request-timeout stamps and their sweepers: the
// instant time.now().unix_milli() names, read as UTC. time.now() converts the
// instant to local calendar time (localtime_r: the zone's rules, a check for
// a zone change) and unix_milli() converts it back — ~0.9 us a frame of a
// connection's reader, under srv.mu (cx-platform-fabric#11, box-p p8).
fn fs_now_ms() i64 {
	return time.utc().unix_milli()
}

// fs_granted is the §11 deny-by-default check: `principal` holds `action` on
// `scope` iff a configured grant row says so ('*' = every scope).
fn fs_granted(cfg &FabricServiceConfig, principal string, action string, scope string) bool {
	grants := cfg.grants[principal] or { return false }
	for g in grants {
		if g.action == action && (g.scope == '*' || g.scope == scope) {
			return true
		}
	}
	return false
}

// ── server state ──────────────────────────────────────────────────────────

struct FsMount {
mut:
	name         string
	tenant       string
	journal_elem cx.Node
	fab_elem     cx.Node // the EMBEDDED fabric composed over the journal —
	// publish/emit/read delegate to stdlib_fabric.v verbatim (the served tier
	// is delivery over the embedded core, never a second implementation).
	// #640 rotation state: the live store URL (updates on each rotation),
	// the hot-store generation (target derivation appends -g<gen+1>), and
	// the in-flight flag — one rotation at a time, publishes refused while
	// it runs (entries appended mid-copy would vanish from the hot window
	// on the swap).
	store_url string
	gen       int = 1
	rotating  bool
	// §10.1: a placement mount, and the journal-open arguments a stream's
	// follower opens its own handle with (its waiting reads never hold the
	// mount handle's sessions)
	placed bool
	jopen  []cx.Node
	jopts  []cx.MapEntry
	// cx-platform-fabric#28: fs_tenure_warm has read through journal_elem
	// once (srv.mu)
	tenure_warm bool
}

struct FsSub {
mut:
	id      int
	conn_id int
	tenant  string
	stream  string // durable stream ('' for a transient subscription)
	channel string // full transient key `<tenant>/<scope>/<name>` ('' for durable)
	label   string // the client-visible channel name (without the tenant prefix)
	pattern BusPattern
	group   string
	observe bool
	active  bool
	// durable delivery state: cursor = next journal seq to scan; committed =
	// the group's committed offset (mirror of the persisted value); inflight =
	// pushed-unacked seqs, len-bounded by the pending window (§19.2).
	cursor    i64
	committed i64
	inflight  []i64
	// xsp.md §5.2 flow control (#560). window: the client-declared credit
	// window from `[subscribe … window=W]` (0 = undeclared → group subs use
	// the server's pending-window; observe subs stay unbounded, the
	// pre-§5 contract). credits: the observe-mode credit balance —
	// decremented per pushed event, replenished by `credit` frames.
	window  int
	credits i64
	// cx-platform-fabric#37 slice E: the largest event frame of this
	// subscription's last pump pass (0 before its first) — a pass reads and
	// renders only the rows its connection can take (fs_pump_row_budget_locked)
	frame_est int
	// dropped counts transient values this WINDOWED subscription missed
	// while its credit balance was exhausted (stream 7 F7, #714 item 6):
	// a transient channel has no log to catch up from, so a credit-paused
	// push is an inherent drop — drop-oldest stays inherent, its MAGNITUDE
	// stops being invisible (the cumulative count rides every subsequent
	// [channel-value] frame as dropped=N).
	dropped i64
	// held is the newest transient value this windowed subscription missed
	// at zero credits (fabric.md §12: latest-wins, drop-oldest inherent) —
	// a newer one replaces it and counts it dropped; its next credit sends it
	held ?cx.Node
	// … or, for a scanned emit's value, its text: the held_len octets at
	// held_at of held_frame (the event frame for held_label at no drops),
	// its head name held_head — no node made of a value nobody is sent
	// (cx-platform-fabric#11); held_frame.len > 0: this is what is held
	held_frame []u8
	held_at    int
	held_len   int
	held_head  string
	held_label string
	// §9.1 redelivery policy (group state; max_deliveries = 0 means none).
	// `counted` marks that this assignment tenure already did its
	// head-of-tail attempt accounting — reset on failover (a new tenure's
	// redelivery is a new attempt).
	max_deliveries i64
	dlq            string
	// charged: the seq this assignment tenure last charged a §9.1 attempt
	// (0 = none) — at the gate, or at an ack that moved the offset past it
	// with entries still in flight (cx-platform-connector#50): an entry is
	// charged once per tenure
	charged i64
	// #642 single-pumper flags: `pumping` marks an fs_pump in flight for
	// this subscription (its render phase runs outside srv.mu); a request
	// arriving mid-pump sets `repump` and the active pumper loops.
	pumping bool
	repump  bool
	counted        bool
	// cx-platform-fabric#15 (RULED: POLL-1): the null replies of `poll`
	// turns HELD on the subscription until a pump pass that snapshots after
	// them has applied, then sent right BEHIND that pass's event frames, in
	// the same locked apply — so a poll after this connection's subscribe,
	// ack, credit or own publish hands what they made deliverable
	// (read-your-writes, the embedded tier's answer; cx-platform-connector#45).
	holds []FsHold
}

// FsHold is one held reply (see FsSub.holds): `armed` is set under srv.mu at
// a pump pass's snapshot, and only an armed hold is released by that pass's
// apply — a hold that landed while a pass was already rendering waits for
// the next pass (the request that added it set `repump`).
struct FsHold {
mut:
	stream i64
	armed  bool
}

struct FsConn {
mut:
	id          int
	net_id      int
	// cx-platform-fabric#33 slice D (CX_FABRIC_TRACE=1): the open's stamps on
	// the monotonic clock — accept, reader start, each attach frame in, its
	// crypto done, its reply queued, the session frame in and its reply
	// queued (otr); the writer's first writes (otw). One line at the session.
	otr []i64
	otw []i64
	handle      &NetHandle = unsafe { nil }
	// the outbound queue (cx-platform-fabric#11): frames the writer has not
	// taken, under oq_mu. A send wakes the writer only when it is parked
	// (oq_idle), and the writer takes everything queued and writes it in one
	// write — a push per frame on a channel signalled the writer's condition
	// once a frame. oq_bytes counts the octets queued and oq_flight_bytes
	// the octets the writer took and is writing: the wedged bound
	// (fs_out_cap_bytes) is their sum.
	oq              [][]u8
	// cx-platform-fabric#11: oq_sid[k] is the stream id the writer writes
	// into its copy of frame oq[k] (fs_stamp_stream), -1 for a frame sent as
	// it is — an emit's event frame is one array on every subscriber's queue
	// (fs_send_stream_locked), not a copy a subscriber made under srv.mu
	oq_sid          []i64
	oq_bytes        int
	oq_flight_bytes int
	// cx-platform-fabric#11: the first frame of oq the writer has not taken —
	// it takes at most fs_write_take_bytes a write (fs_writer_take_locked),
	// and the frames before oq_at are its, their places emptied
	oq_at int
	// cx-platform-fabric#11: the queue arrays the writer took and gave back
	// emptied (fs_writer_give_back), the queue's at its next take — a queue
	// that began from nothing after every take grew again as it filled
	oq_spare     [][]u8
	oq_sid_spare []i64
	oq_idle    bool
	oq_closed  bool
	oq_mu      &sync.Mutex     = sync.new_mutex()
	oq_sem     &sync.Semaphore = sync.new_semaphore()
	out_writes i64 // writes the writer made (fabric_coalesce_test.v reads it)
	oq_inline  i64 // frames a sender wrote on the socket itself (fs_send_inline)
	// cx-platform-fabric#11: no reader waits for this connection before this
	// instant (time.sys_mono_now): a wait for it ran its whole length
	lead_skip_until i64
	oq_wakes   i64 // sends that woke (or held a wake for) the parked writer
	// cx-platform-fabric#11: writers this one posts when it wakes (a share of
	// an emit's wakes, fs_post_wakes), under oq_mu; oq_gone: the writer has
	// ended and hands nothing on
	wake_next []&FsConn
	oq_gone   bool
	// cx-platform-fabric#35: the subscriptions whose pump stopped at the
	// pump's byte mark on this connection (fs_pump_parks_locked), under oq_mu;
	// the writer pumps them again once its queue drains to fs_pump_out_low
	oq_parked []int
	// cx-platform-fabric#37: the smallest frame a parked pump on this
	// connection waits to place (fs_pump_parks_locked), under oq_mu; the
	// writer resumes the parked pumps only once that frame would be admitted
	// (fs_writer_step_locked) — 0 with none parked
	oq_park_need int
	// cx-platform-fabric#11: the reader's place in the handle's read buffer
	// (the octets before rd_at are frames it has answered, fs_read_frame) and
	// the buffer its socket reads fill, kept while frames flow
	rd_at  int
	rd_tmp []u8
	// RULED: FRAME-1 (cx-platform-fabric#20): a frame header whose payload
	// length is above max-frame-bytes — its stream id and length, answered
	// with a named refusal before the connection closes
	big_stream i64
	big_len    i64
	// cx-platform-fabric#11: the reader's next socket read first looks at
	// the socket without parking for up to rd_spin_ns (fs_read_spin; 0: it
	// parks at once) — its reader arms it at a frame that came as a paced
	// flow (rd_prev_ns: the frame before it, fs_reader_spin_for). rd_spins
	// counts the spins, rd_spin_hits the ones that read octets.
	// cx-platform-fabric#11: what the connection's last ask of its socket
	// left it to send without asking again (fs_send_inline, under oq_mu):
	// snd_room octets, snd_used of them sent; snd_asks counts the asks,
	// snd_sent the octets its inline sends put on the socket
	snd_room int
	snd_used int
	snd_asks i64
	snd_sent i64
	rd_spin_ns   i64
	rd_prev_ns   i64
	rd_spins     i64
	rd_spin_hits i64
	// cx-platform-fabric#11: the turns of this connection run on a thread of
	// their own after attach (fs_side_turn: its subscribes and unsubscribes)
	side_turns i64
	// cx-platform-fabric#11: what this connection's last scanned emit worked
	// out under srv.mu and its next emit on the same channel needs again
	// (fs_emit_targets_locked) — the publish grant on em_label, the channel's
	// key, the tenant's mount, and the live transient subscriptions on the
	// channel with their connections, in srv.subs order. Good while
	// srv.subs_gen is em_gen (no subscription came or went since)
	em_label   string
	em_gen     i64
	em_ok      bool
	em_key     string
	em_mount   &FsMount = unsafe { nil }
	// the mount's open fabric (nil: its handle did not answer one) — an emit
	// read the handle's number from its text to find it
	em_fab &FabricState = unsafe { nil }
	// the channel's latest-value slot in em_fab (fab_latest_slot; nil: no fabric)
	em_slot &FabLatest = unsafe { nil }
	em_targets []&FsSub
	em_conns   []&FsConn
	open        bool
	established bool
	principal   string
	tenant      string
	last_seen   i64 // unix_milli of the last inbound frame (liveness, §19.3)
	created     i64
	// the one pending handshake (connection-scoped: M1 arrived, M3 awaited)
	has_pend      bool
	pend_m1       cx.Element
	pend_m2       cx.Element
	pend_eph_priv []u8
	// the §4.4a transcript-confirmed semantic feature set (from M4's
	// [confirmed]); the post-attach advert RESTATES this, never extends it.
	confirmed_features string
}

// FsResponder is one §12.1 responder registration: the connection answering
// calls on a channel — sticky-exclusive per (tenant, channel), freed on
// connection death.
struct FsResponder {
mut:
	id      int
	conn_id int
	tenant  string
	label   string // the client-visible channel name
}

// FsPending is one in-flight §12.1 call: the requester blocks client-side on
// its own stream id while the server-assigned correlation id rides to the
// responder and back. Expired by the sweeper (request-timeout-ms); failed
// loudly on responder death.
struct FsPending {
mut:
	requester_conn   int
	requester_stream i64
	responder_conn   int
	created          i64
}

@[heap]
pub struct FabricServer {
mut:
	mu        &sync.Mutex   = unsafe { nil }
	state     &store.ServiceState = unsafe { nil }
	cfg       FabricServiceConfig
	mounts    map[string]&FsMount // keyed by tenant (the attach router, §19.4)
	conns     map[int]&FsConn
	subs      map[int]&FsSub
	assigns   map[string]int // "<tenant>\x00<stream>\x00<group>" → owning sub id
	next_conn int
	next_sub  int
	// §12.1 request-reply state.
	resp      map[int]&FsResponder
	resp_chan map[string]int // "<tenant>/<label>" → responder id
	pending   map[i64]&FsPending
	next_resp int
	// correlation ids live in a high band so a pushed request frame's stream
	// id can never read as one of the client's own verb-turn ids.
	next_corr i64 = 1000000000
	// pump_q — subscriptions awaiting a delivery pass (#642): verb handlers
	// request under srv.mu (fs_pump_request_locked), the connection loops
	// drain OUTSIDE it (fs_drain_pumps), so the journal read + frame render
	// never run under the sequencer lock.
	pump_q []int
	// rotate_q — mount rotations awaiting the heavy copy (#640): the verb
	// handler validates + marks the mount rotating under srv.mu; the drain
	// runs journal-rotate (the tail copy) with the lock RELEASED and swaps
	// the mount under a re-acquired lock.
	rotate_q []FsRotateJob
	// §10.1 followers: "<tenant>\x00<stream>" of each placement-mount stream
	// a follower thread is reading for this node's durable subscriptions
	follows map[string]bool
	// §10.1 group tenures on placement mounts, keyed as `assigns`; and this
	// process's node id in their records
	tenures map[string]&FsTenure
	node_id string
	// cx-platform-fabric#11: while a reader dispatches a frame with another
	// whole frame already buffered behind it (wake_defer), a send that would
	// wake a parked writer holds the wake in `wakes`; the reader posts them
	// after the last frame it has (fs_flush_wakes_locked), so a publisher's
	// burst wakes each subscriber's writer once, not once an event
	wake_defer bool
	wakes      []&FsConn
	// cx-platform-fabric#11: the request the reader parsed (and for an emit,
	// rendered) before srv.mu, for the verb turn in progress
	pre FsPre
	// cx-platform-fabric#11: inline_ok — the turn in progress is a reader's
	// with no other whole frame buffered behind its frame (a paced frame, not
	// a burst): its sends to idle connections go on their sockets from the
	// reader (fs_send_stream_locked); inline_buf is the frame copy they send
	inline_ok  bool
	inline_buf []u8
	// cx-platform-fabric#11: the connection with the most octets queued and in
	// its writer's hands among those the turn in progress sent to, and that
	// count (fs_send_stream_locked); the turn's reader lets it catch up
	// (fs_wait_lead). lead_peak: the highest count a reader began a wait at
	lead_conn  &FsConn = unsafe { nil }
	lead_bytes int
	lead_peak  int
	// cx-platform-fabric#11: the times a connection's reader took srv.mu for
	// its frames' turns (fabric_emit_batch_test.v reads it)
	turn_locks i64
	// cx-platform-fabric#11: subs_gen moves whenever a subscription comes or
	// goes (subscribe, unsubscribe, its connection's end) — a connection's
	// list of an emit channel's subscriptions is good for one value of it
	// (FsConn.em_gen); target_lists counts the lists made
	// (fabric_emit_turn_test.v reads it)
	subs_gen     i64 = 1
	target_lists i64
	// cx-platform-fabric#28: the times a tenure's holder looked at its shutdown
	// and its subscriptions while it idled (fs_tenure_hold_idle; written by
	// the tenure threads with no lock, fabric_tenure_wake_test.v reads it)
	tenure_idle_looks i64
	// cx-platform-fabric#11: racc_conn — the connection whose batched emit
	// turns are running (fs_emit_batch_locked; nil: none), and racc — their
	// replies not yet on its queue, in order: one array and one push a batch.
	// Any other frame for that connection is queued after them
	// (fs_send_conn_locked puts them on first)
	racc_conn &FsConn = unsafe { nil }
	racc      []u8
	// cx-platform-fabric#11: the frame caches fan-outs made
	// (fabric_fan_cache_test.v reads it)
	fan_caches i64
	// the scanned values made into nodes from their text (FsVal.get): none
	// for an emit whose subscribers take its frame as it was scanned
	value_parses i64
	// cx-platform-fabric#11: the times fs_drain_pumps / fs_drain_rotations
	// took srv.mu to look at their queues (fabric_one_lock_test.v reads it)
	drain_looks i64
	// how long a writer whose last take was more than one frame waits for
	// more before it parks (0: fs_writer_linger_ns; fabric_linger_test.v
	// sets it)
	writer_linger_ns i64
	// how long a reader in a paced flow looks at its socket before it parks
	// (0: fs_reader_spin_ns; below 0: never; fabric_reader_spin_test.v)
	reader_spin_ns i64
}

// FsRotateJob is one queued mount rotation (#640).
struct FsRotateJob {
	tenant    string
	conn_id   int
	stream    i64 // the requester's verb-turn stream id (the reply address)
	keep_n    int
}

fn fs_assign_key(tenant string, stream string, group string) string {
	return '${tenant}\x00${stream}\x00${group}'
}

// new_fabric_server opens every configured mount (journal over its store,
// embedded fabric over the journal) and returns the ready-to-serve state.
// Store capability gating applies at the journal-open effect points exactly
// as embedded fabric documents — the CLI's --allow-* flags are the authority.
pub fn new_fabric_server(cfg FabricServiceConfig) !&FabricServer {
	mut srv := &FabricServer{
		mu:    sync.new_mutex()
		state: store.new_service_state()
		cfg:   cfg
	}
	srv.node_id = (crypto_random_octets(8) or { []u8{len: 8} }).hex()
	for m in cfg.mounts {
		mut jargs := [bus_str(m.store_url), bus_str(m.tenant)]
		mut jopts := []cx.MapEntry{}
		if m.hash_algo != '' {
			jopts << session_kv('hash-algo', bus_str(m.hash_algo))
		}
		if m.xsp_did != '' {
			// the mount's client identity rides journal-open's opts to the
			// store open (cx-private#1098).
			jopts << session_kv('xsp-did', bus_str(m.xsp_did))
			jopts << session_kv('xsp-seed-env', bus_str(m.xsp_seed_env))
		}
		if m.placement {
			// §10.1: each stream's appends and reads go to the group the
			// placement routes it to (distributed_store.md §5.4)
			jopts << session_kv('placement', bus_str('true'))
			if m.voters != '' {
				jopts << session_kv('group-voters', bus_str(m.voters))
			}
		}
		if m.placement {
			// cx-platform-fabric#18: the mount handle's reads (the pump's
			// slices) wait at a voter that has applied this handle's
			// acknowledged appends (journal.md group-read); kept out of
			// jopts, which the tenure loop extends with linearizable
			mut mopts := jopts.clone()
			mopts << session_kv('group-read', bus_str('own-writes'))
			jargs << cx.mk_map(mopts)
		} else if jopts.len > 0 {
			jargs << cx.mk_map(jopts)
		}
		jn := store.journal_stdlib_builtin('journal-open', jargs) or {
			return error('open fabric "${m.name}": journal-open unavailable')
		}
		if is_err_value(jn) {
			// #655: the mount error renders the FULL err node — the journal's
			// open-time failures carry the underlying refusal as a [cause]
			// child (#644), and printing only the outer message hid it (the
			// URL is redacted; the raw node carries the userinfo token).
			return error('open fabric "${m.name}" (${store.store_url_redact_userinfo(m.store_url)}): ${render_canonical(jn)}')
		}
		fn_ := fabric_open([jn])
		if is_err_value(fn_) {
			return error('open fabric "${m.name}": ${store.svc_err_text(fn_)}')
		}
		srv.mounts[m.tenant] = &FsMount{
			name:         m.name
			tenant:       m.tenant
			journal_elem: jn
			fab_elem:     fn_
			store_url:    m.store_url
			gen:          1
			placed:       m.placement
			jopen:        jargs
			jopts:        jopts
		}
	}
	return srv
}

// fabric_server_state exposes the readiness model to the CLI (health loop).
pub fn fabric_server_state(mut srv FabricServer) &store.ServiceState {
	return srv.state
}

// fabric_serve_shutdown closes every mount's journal (which persists and
// releases its owned store) after the accept loop drains — the durability
// barrier symmetric with store-serve's shutdown checkpoint.
pub fn fabric_serve_shutdown(mut srv FabricServer) {
	srv.mu.lock()
	mut ids := srv.conns.keys()
	for id in ids {
		fs_close_conn_locked(mut srv, id)
	}
	for _, m in srv.mounts {
		store.journal_stdlib_builtin('journal-close', [m.journal_elem]) or { continue }
	}
	srv.mu.unlock()
}

// ── frame plumbing ────────────────────────────────────────────────────────
//
// The frame encoders are Ring 1's (xsp_text_frame_bytes / xsp_bin_frame_bytes in
// vcx/code/stdlib_xsp.v) and the frame reader is the store's (xsp_read_frame in
// vcx/store/store_xsp_frame.v): the store's XSP client, peer and server frame
// with them too and may not import fabric (RS-24, owner D34a).

// fs_text_frame_bytes — the text frame xsp_text_frame_bytes encodes, built as
// octets from the payload's canonical text (xsp_frame_octets, the layout
// xsp_encode_one answers) with no bytes value imaged in hex and read back
// (cx-platform-fabric#11: ~23 % of the publisher's reader thread on the rate
// rows). A negative stream id takes the Ring 1 encoder as before.
fn fs_text_frame_bytes(ftype string, stream i64, payload cx.Node) ?[]u8 {
	if stream < 0 {
		b := xsp_text_frame_bytes(ftype, stream, payload)?
		return b
	}
	tcode := xsp_type_code_of(ftype)?
	return xsp_frame_octets(tcode, u64(stream), '', false, false, render_canonical(payload).bytes()) or {
		return none
	}
}

fn fs_reply_bin_locked(mut srv FabricServer, conn_id int, stream i64, payload cx.Node) {
	b := xsp_bin_frame_bytes('reply', stream, payload) or { return }
	fs_send_locked(mut srv, conn_id, b)
}

fn fs_error_bin_locked(mut srv FabricServer, conn_id int, stream i64, err_node cx.Node) {
	b := xsp_bin_frame_bytes('error', stream, err_node) or { return }
	fs_send_locked(mut srv, conn_id, b)
}

// fs_out_cap_bytes — the octets a connection's outbound queue holds (queued
// and in the writer's hands) before the connection is closed as wedged
// (§19.2): NATS core's slow-consumer bound, max_pending, 64 MB a connection
// (cx-platform-fabric#11: a bound of 1024 frames, ~1 MB of 1 KB events, closed
// subscribers a few milliseconds behind a publisher at ~19k events/s)
const fs_out_cap_bytes = 64 * 1024 * 1024

// fs_pump_out_mark — cx-platform-fabric#35: the octets a connection's
// outbound queue holds (queued and in the writer's hands) past which the pump
// frames no more events for it. The pump paced a subscription by a COUNT of
// events (the pending window, or none for an unwindowed one: a window of the
// journal's fs_pump_window entries a round), so 16 events of 4 MB filled the
// fs_out_cap_bytes bound and a subscriber reading at full speed was closed as
// wedged (the 100 x 4 MB walk of cx-platform-connector#55, box-p dc55b-t7: every
// run). A pump at the mark stops before the event (its cursor stays) and the
// connection's writer pumps it again once the queue drains to fs_pump_out_low.
// One event goes on an empty queue whatever its size (the frame bound refuses
// one above max-frame-bytes), so the queue a pump fills stays under
// fs_pump_out_mark + one frame, inside the wedged bound.
const fs_pump_out_mark = fs_out_cap_bytes / 4

const fs_pump_out_low = fs_pump_out_mark / 2

// fs_pump_parks_locked — whether subscription `s`'s pump stops before an
// event frame of `n` octets: its connection's queue is not empty and the frame
// would take it past fs_pump_out_mark. A stopped pump is recorded on the
// connection (oq_parked) under the queue's lock, where the writer reads it
// after each write. Caller holds srv.mu.
fn fs_pump_parks_locked(mut srv FabricServer, s &FsSub, n int) bool {
	mut c := srv.conns[s.conn_id] or { return false }
	c.oq_mu.lock()
	q := c.oq_bytes + c.oq_flight_bytes
	if q > 0 && q + n > fs_pump_out_mark {
		if s.id !in c.oq_parked {
			c.oq_parked << s.id
		}
		if c.oq_park_need == 0 || n < c.oq_park_need {
			c.oq_park_need = n
		}
		c.oq_mu.unlock()
		return true
	}
	c.oq_mu.unlock()
	return false
}

// FsWriterStep — what a connection's writer does next (fs_writer_step_locked)
enum FsWriterStep {
	resume // pump the parked subscriptions again
	take   // take queued frames and write them
	idle   // nothing queued: wait on oq_sem
}

// fs_writer_step_locked — cx-platform-fabric#37: the writer's next step, its
// flight written (oq_flight_bytes 0). A parked pump is resumed only when the
// frame it waits to place (oq_park_need) would be admitted
// (fs_pump_parks_locked): on an empty queue, or at fs_pump_out_low with room
// for it under fs_pump_out_mark. Resuming while the pump would park again
// livelocked the writer — it resumed before every write, and a small frame
// queued ahead of an event over 8 MiB was never written (the 17 MB event of
// the fabric umbrella's raised-bound test: 0 of 3 delivered). While the pump
// would park, the writer writes. Caller holds c.oq_mu.
fn fs_writer_step_locked(c &FsConn) FsWriterStep {
	q := c.oq_bytes + c.oq_flight_bytes
	if c.oq_parked.len > 0 && (q == 0
		|| (q <= fs_pump_out_low && q + c.oq_park_need <= fs_pump_out_mark)) {
		return .resume
	}
	if c.oq.len == 0 {
		return .idle
	}
	return .take
}

// fs_writer_take_parked_locked — the parked subscriptions a writer resumes,
// cleared from the connection. Caller holds c.oq_mu.
fn fs_writer_take_parked_locked(mut c FsConn) []int {
	parked := c.oq_parked.clone()
	c.oq_parked.clear()
	c.oq_park_need = 0
	return parked
}

// fs_pump_first_rows — cx-platform-fabric#37 slice E: the rows a
// subscription's first pass reads, before it knows its frames' size
const fs_pump_first_rows = 16

// fs_pump_row_budget_locked — cx-platform-fabric#37 slice E: the rows a pump
// pass reads and renders for subscription `s` (at most `room`): as many of
// its frames (frame_est) as fit under fs_pump_out_mark on its connection, at
// least one. A pass read and rendered its whole window (up to the pending
// window's 256 rows: a 100 x 4 MB backlog, 400 MB of frames) and admitted
// the ~4 the mark takes; each resume did it again — about 5 GB rendered on
// the writer's thread to deliver 400 MB, and a walk's poll answered past its
// 10 s request bound (box-p d37a/walkpin run 2). Caller holds srv.mu.
fn fs_pump_row_budget_locked(mut srv FabricServer, s &FsSub, room int) int {
	if s.frame_est <= 0 {
		return if room < fs_pump_first_rows { room } else { fs_pump_first_rows }
	}
	mut c := srv.conns[s.conn_id] or { return room }
	c.oq_mu.lock()
	q := c.oq_bytes + c.oq_flight_bytes
	c.oq_mu.unlock()
	byte_room := if q >= fs_pump_out_mark { 0 } else { fs_pump_out_mark - q }
	mut n := byte_room / s.frame_est
	if n < 1 {
		n = 1
	}
	return if n < room { n } else { room }
}

// fs_send_locked enqueues frame bytes on a connection's outbound queue.
// Caller holds srv.mu. A full queue means the consumer's socket is wedged
// well past the pending window — the connection is closed as dead rather
// than ever blocking the sequencer (§19.2). A parked writer is woken once
// (held in srv.wakes while srv.wake_defer); a busy one takes the frame with
// the rest of the queue when its write returns.
fn fs_send_locked(mut srv FabricServer, conn_id int, b []u8) {
	fs_send_stream_locked(mut srv, conn_id, b, -1)
}

// fs_send_stream_locked — fs_send_locked of frame `b` for stream `sid`: the
// queue holds `b` itself, shared with every other connection it is sent to
// (nobody writes into it), and the connection's writer writes `sid` into its
// own copy as it takes the frame (sid -1: the frame as it is)
fn fs_send_stream_locked(mut srv FabricServer, conn_id int, b []u8, sid i64) {
	mut c := srv.conns[conn_id] or { return }
	fs_send_conn_locked(mut srv, mut c, b, sid)
}

// fs_send_conn_locked — fs_send_stream_locked for the connection itself (a
// caller that holds it: no look in srv.conns a send)
fn fs_send_conn_locked(mut srv FabricServer, mut c FsConn, b []u8, sid i64) {
	if !c.open {
		return
	}
	if srv.racc.len > 0 && voidptr(srv.racc_conn) == voidptr(c) {
		// the batch's replies so far go before this frame
		fs_flush_replies_locked(mut srv)
		if !c.open {
			return
		}
	}
	conn_id := c.id
	c.oq_mu.lock()
	if c.oq_bytes + c.oq_flight_bytes + b.len > fs_out_cap_bytes {
		c.oq_mu.unlock()
		eprintln('cx fabric-serve: connection ${conn_id} outbound queue wedged — closing')
		fs_close_conn_locked(mut srv, conn_id)
		return
	}
	mut item := unsafe { b }
	mut item_sid := sid
	if srv.inline_ok && c.oq_idle && c.oq.len == 0 {
		// cx-platform-fabric#11: a paced frame (its reader has no other
		// frame buffered) to a connection whose writer is parked on an
		// empty queue, nothing in its hands, goes on the socket from here
		// — one send that does not wait — with no wake of the writer: a
		// parked thread's wake-up was the fan-out rows' p99 (0.23 / 0.64 ms
		// at 1 / 10 subscribers against NATS core's 0.16, box-p r9x). The
		// connection's oq_mu is held, and every send to it holds srv.mu, so
		// its frames keep their order; what the kernel did not take is
		// queued for the writer as before.
		srv.inline_buf.clear()
		srv.inline_buf << b
		if sid >= 0 {
			fs_stamp_stream(mut srv.inline_buf, 0, sid)
		}
		n := fs_send_inline(mut c, srv.inline_buf)
		if n == b.len {
			c.oq_inline++
			c.oq_mu.unlock()
			return
		}
		if n > 0 {
			// the rest of the frame, its stream id already written
			item = srv.inline_buf[n..].clone()
			item_sid = -1
		}
	}
	c.oq << item
	c.oq_sid << item_sid
	c.oq_bytes += item.len
	if c.oq_bytes + c.oq_flight_bytes > srv.lead_bytes {
		srv.lead_bytes = c.oq_bytes + c.oq_flight_bytes
		srv.lead_conn = c
	}
	wake := c.oq_idle
	c.oq_idle = false
	if wake {
		c.oq_wakes++
	}
	c.oq_mu.unlock()
	if wake {
		if srv.wake_defer {
			srv.wakes << c
		} else {
			c.oq_sem.post()
		}
	}
}

// fs_flush_replies_locked queues the replies of the batched emit turns in
// progress (srv.racc) on their connection, as one array (caller holds srv.mu)
fn fs_flush_replies_locked(mut srv FabricServer) {
	if srv.racc.len == 0 || isnil(srv.racc_conn) {
		srv.racc = []u8{}
		return
	}
	mut c := srv.racc_conn
	b := srv.racc
	srv.racc = []u8{}
	fs_send_conn_locked(mut srv, mut c, b, -1)
}

// fs_send_inline — one send of `b` on the connection's plain TCP socket that
// does not wait; the octets the kernel took (0 for a buffer without room, a
// fault, a TLS or unix connection, or no socket: the writer sends those, and
// meets the fault).
//
// The caller holds srv.mu, so this must never wait. On macOS a send on a
// blocking socket waits until the kernel has taken every octet, whatever
// MSG_DONTWAIT says, once the send buffer is short of the frame (measured:
// an 8 MiB frame to a peer that reads nothing never returned). There the
// frame is sent only when the buffer's free room (its size, SO_SNDBUF, less
// the octets not yet sent, SO_NWRITE) holds all of it, and the kernel then
// takes it whole.
fn fs_send_inline(mut c FsConn, b []u8) int {
	if b.len == 0 || isnil(c.handle) || !isnil(c.handle.ssl) || isnil(c.handle.conn) {
		return 0
	}
	fd := c.handle.conn.sock.handle
	$if macos {
		// cx-platform-fabric#11: the room is asked once in many sends. The
		// kernel only takes octets out of the buffer between two asks, so
		// after an ask that saw `room` free, sends of up to `room` octets in
		// all fit without another; the connection spends half of that
		// (snd_room; the other half is the margin for a buffer the kernel
		// resizes meanwhile) and asks again when a frame passes what is left.
		// Three system calls a paced frame were two asks and the send.
		if b.len > c.snd_room - c.snd_used {
			mut size := int(0)
			mut held := int(0)
			mut l := u32(sizeof(int))
			c.snd_asks++
			c.snd_room = 0
			c.snd_used = 0
			if C.getsockopt(fd, C.SOL_SOCKET, C.SO_SNDBUF, &size, &l) != 0 {
				return 0
			}
			l = u32(sizeof(int))
			if C.getsockopt(fd, C.SOL_SOCKET, C.SO_NWRITE, &held, &l) != 0 {
				return 0
			}
			if b.len > size - held {
				return 0
			}
			c.snd_room = (size - held) / 2
		}
	}
	r := C.send(i32(fd), b.data, usize(b.len), i32(net.msg_dontwait | net.msg_nosignal))
	if r > 0 {
		c.snd_used += int(r)
		c.snd_sent += i64(r)
		return int(r)
	}
	c.snd_room = 0
	c.snd_used = 0
	return 0
}

// fs_flush_wakes_locked posts the writer wakes held while a reader had
// another frame buffered (caller holds srv.mu)
fn fs_flush_wakes_locked(mut srv FabricServer) {
	for mut c in srv.wakes {
		c.oq_sem.post()
	}
	srv.wakes.clear()
}

// fs_take_wakes_locked takes the writer wakes held in srv.wakes (caller holds
// srv.mu), to be posted with fs_post_wakes once the lock is let go
// (cx-platform-fabric#11: the wakes' pthread_cond_signal was ~32 % of the
// publisher's reader thread, under the sequencer lock)
fn fs_take_wakes_locked(mut srv FabricServer) []&FsConn {
	if srv.wakes.len == 0 {
		return []&FsConn{}
	}
	w := srv.wakes
	srv.wakes = []&FsConn{}
	return w
}

// fs_post_wakes posts each taken writer wake (no lock held; a writer whose
// connection closed meanwhile was posted by the teardown too and ends)
//
// More than fs_wake_fan wakes fan out as a tree: the poster posts
// fs_wake_fan writers and hands each a share of the rest (wake_next), which
// that writer posts the same way when it wakes (fs_hand_on_wakes) — one
// thread signalling 100 parked writers in turn, ~5 us each, woke the last
// ~0.5 ms after the first (fan-out 100 subscribers, box-p r9x).
fn fs_post_wakes(mut wakes []&FsConn) {
	if wakes.len <= fs_wake_fan {
		for mut c in wakes {
			c.oq_sem.post()
		}
		return
	}
	rest := wakes[fs_wake_fan..]
	per := (rest.len + fs_wake_fan - 1) / fs_wake_fan
	for h in 0 .. fs_wake_fan {
		mut c := wakes[h]
		lo := h * per
		hi := if lo + per < rest.len { lo + per } else { rest.len }
		mut direct := false
		if lo < hi {
			c.oq_mu.lock()
			if c.oq_gone {
				direct = true
			} else {
				c.wake_next << rest[lo..hi]
			}
			c.oq_mu.unlock()
		}
		c.oq_sem.post()
		if direct {
			mut share := rest[lo..hi].clone()
			fs_post_wakes(mut share)
		}
	}
}

// fs_wake_fan — the writers a poster wakes itself before it hands the rest on
const fs_wake_fan = 4

// fs_hand_on_wakes posts the share of an emit's wakes this writer was handed
// (wake_next), the same way (fs_post_wakes)
fn fs_hand_on_wakes(mut c FsConn) {
	c.oq_mu.lock()
	if c.wake_next.len == 0 {
		c.oq_mu.unlock()
		return
	}
	mut next := unsafe { c.wake_next }
	c.wake_next = []&FsConn{}
	c.oq_mu.unlock()
	fs_post_wakes(mut next)
}

// fs_frame_buffered — the connection's read buffer already holds a whole
// XSP frame (xsp.md §2: 13 header octets, the principal, a 4-octet payload
// length, the payload), so its reader dispatches another without a read
fn fs_frame_buffered(h &NetHandle) bool {
	return fs_frame_buffered_at(h, 0)
}

// fs_frame_buffered_at — fs_frame_buffered of the buffer from octet `at` (a
// reader's place in it, FsConn.rd_at)
fn fs_frame_buffered_at(h &NetHandle, at int) bool {
	if isnil(h) {
		return false
	}
	r := h.rbuf
	n := r.len - at
	if at < 0 || n < 17 {
		return false
	}
	plen := (int(r[at + 11]) << 8) | int(r[at + 12])
	if n < 17 + plen {
		return false
	}
	mut paylen := i64(0)
	for i in at + 13 + plen .. at + 17 + plen {
		paylen = (paylen << 8) | i64(r[i])
	}
	return i64(n) >= 17 + i64(plen) + paylen
}

// fs_read_tmp_small / fs_read_tmp_flow — a reader's socket read buffer: 4 KiB,
// and 64 KiB once a read filled it (frames are flowing)
const fs_read_tmp_small = 4096
const fs_read_tmp_flow = 65536

// fs_read_frame reads ONE whole XSP frame off connection `c` — what
// store.xsp_read_frame answers for the same octets (the frame's bytes; idle
// when a deadline tick passes with nothing buffered; closed on EOF, a fault,
// an unknown version, a payload above `max_bytes`, or 30 deadline laps inside
// one of the frame's three parts) — read in place (cx-platform-fabric#11).
// xsp_read_frame takes a frame in three exact reads, each a buffer of its own
// and a move of everything buffered behind it down the connection's buffer,
// then copies the three into the frame: four allocations and, with a 4 KiB
// read ahead, ~6 KiB moved for a 1 KB frame, a socket read every four frames
// (~2 us a frame of the publisher's reader, box-p p8). Here the reader keeps
// its place in the handle's buffer (FsConn.rd_at): a frame is one copy out of
// it, the octets behind it stay where they are, and only a partial frame's
// octets move down before the next socket read, which takes up to 64 KiB
// once frames flow.
fn fs_read_frame(mut c FsConn, max_bytes i64) (store.XspReadStatus, []u8) {
	st, b := fs_read_frame_view(mut c, max_bytes)
	if st == .frame {
		return st, b.clone()
	}
	return st, b
}

// fs_read_frame_view — fs_read_frame, the frame answered where it stands in
// the connection's read buffer, good until the next read on the connection
// (cx-platform-fabric#11: the emit scan reads a frame once and keeps nothing
// of it, so a burst's frames are not copied out first — an allocation and a
// copy of the frame an emit). A caller that keeps the frame, or anything
// that points into it, takes fs_read_frame's copy.
fn fs_read_frame_view(mut c FsConn, max_bytes i64) (store.XspReadStatus, []u8) {
	mut h := c.handle
	mut lapses := 0
	mut part := 0 // 0 the 13 header octets, 1 the principal and payload length, 2 the payload
	for {
		avail := h.rbuf.len - c.rd_at
		if avail >= 13 {
			b := c.rd_at
			if h.rbuf[b] != code.xsp_version {
				return store.XspReadStatus.closed, []u8{}
			}
			plen := (int(h.rbuf[b + 11]) << 8) | int(h.rbuf[b + 12])
			if part < 1 {
				part = 1
				lapses = 0
			}
			if avail >= 17 + plen {
				mut paylen := i64(0)
				for i in b + 13 + plen .. b + 17 + plen {
					paylen = (paylen << 8) | i64(h.rbuf[i])
				}
				if paylen > max_bytes {
					mut sid := i64(0)
					for i in b + 2 .. b + 10 {
						sid = (sid << 8) | i64(h.rbuf[i])
					}
					c.big_stream = sid
					c.big_len = paylen
					return store.XspReadStatus.closed, []u8{}
				}
				if part < 2 {
					part = 2
					lapses = 0
				}
				total := 17 + plen + int(paylen)
					if avail >= total {
					mut out := unsafe { (&u8(h.rbuf.data) + b).vbytes(total) }
					c.rd_at += total
					if c.rd_at == h.rbuf.len {
						c.rd_at = 0
						if h.rbuf.cap > 1048576 {
							// a large frame's buffer is not kept for the small frames
							// after it: the frame answered is a copy
							out = out.clone()
							h.rbuf = []u8{}
						} else {
							// the octets stay where they are until the next socket read
							h.rbuf.trim(0)
						}
					}
					return store.XspReadStatus.frame, out
				}
			}
		}
		if h.eof {
			return store.XspReadStatus.closed, []u8{}
		}
		if c.rd_at > 0 {
			// a partial frame's octets move down; no slice of the buffer is taken
			unsafe { vmemmove(h.rbuf.data, &u8(h.rbuf.data) + c.rd_at, avail) }
			h.rbuf.trim(avail)
			c.rd_at = 0
		}
		if c.rd_tmp.len == 0 {
			c.rd_tmp = []u8{len: fs_read_tmp_small}
		}
		if c.rd_spin_ns > 0 {
			// a paced flow: the next frame is looked for before the park
			rd := fs_read_spin(mut c)
			c.rd_spin_ns = 0 // one spin a read: what follows parks
			if rd > 0 {
				unsafe { h.rbuf.push_many(c.rd_tmp.data, rd) }
				if rd == c.rd_tmp.len && c.rd_tmp.len < fs_read_tmp_flow {
					c.rd_tmp = []u8{len: fs_read_tmp_flow}
				}
				continue
			}
		}
		net_arm_read_deadline(mut h)
		kind, rd := net_h_read_step(mut h, mut c.rd_tmp)
		match kind {
			.timeout {
				if h.rbuf.len == 0 {
					c.rd_tmp = []u8{} // an idle connection keeps no read buffer
					return store.XspReadStatus.idle, []u8{}
				}
				lapses++
				if lapses >= 30 {
					return store.XspReadStatus.closed, []u8{}
				}
			}
			.eof {
				return store.XspReadStatus.closed, []u8{}
			}
			.data {
				unsafe { h.rbuf.push_many(c.rd_tmp.data, rd) }
				if rd == c.rd_tmp.len && c.rd_tmp.len < fs_read_tmp_flow {
					c.rd_tmp = []u8{len: fs_read_tmp_flow}
				}
			}
		}
	}
	return store.XspReadStatus.closed, []u8{}
}

// fs_reader_spin_ns — how long a reader in a paced flow looks at its socket
// before it parks in its read; fs_reader_flow_ns — a frame this soon after the
// one before it is a paced flow's.
//
// cx-platform-fabric#11: a paced flow (an event, its receipts, the next
// event) leaves every thread of the daemon parked between events, and a box
// that sees nothing running lowers its cores' performance state: box-p's
// fan-out rows held one window of events 10 to 20 ms into each row in which
// the fan-out's sends cost 1.7 times the CPU time and the receipts came three
// times as far apart (0.95 - 1.1 ms an event against 0.36 at 100 subscribers)
// — there with the collector off in both processes, gone with one busy
// thread beside the row (box-p a1 - a4). The reader of a flowing connection is
// that thread, for the gap between two events and no longer: it costs a
// core's time only while frames come less than fs_reader_flow_ns apart, at
// most fs_reader_spin_ns a frame, and nothing on an idle connection.
const fs_reader_spin_ns = i64(200_000)
const fs_reader_flow_ns = i64(1_000_000)

// fs_reader_flowing — a frame read at `now_ns` whose connection's frame
// before it was read at `prev_ns` (0: none) came as a paced flow
fn fs_reader_flowing(prev_ns i64, now_ns i64) bool {
	return prev_ns > 0 && now_ns - prev_ns < fs_reader_flow_ns
}

// fs_reader_spin_for — the spin a reader arms at a frame read at `now_ns`
// (FsConn.rd_spin_ns): the server's (reader_spin_ns; fs_reader_spin_ns at 0,
// none below 0) for a paced flow's frame, none for any other
fn fs_reader_spin_for(srv &FabricServer, prev_ns i64, now_ns i64) i64 {
	if srv.reader_spin_ns < 0 || !fs_reader_flowing(prev_ns, now_ns) {
		return 0
	}
	return if srv.reader_spin_ns > 0 { srv.reader_spin_ns } else { fs_reader_spin_ns }
}

// fs_read_spin looks at connection `c`'s plain TCP socket without parking
// for up to c.rd_spin_ns: the octets it read into c.rd_tmp, or 0 — nothing
// came, the peer closed, a fault, a TLS or unix connection (the parked read
// that follows meets each as before). No lock is held.
fn fs_read_spin(mut c FsConn) int {
	h := c.handle
	if isnil(h) || !isnil(h.ssl) || isnil(h.conn) || c.rd_tmp.len == 0 {
		return 0
	}
	fd := h.conn.sock.handle
	c.rd_spins++
	t0 := time.sys_mono_now()
	for {
		r := C.recv(i32(fd), c.rd_tmp.data, usize(c.rd_tmp.len), i32(net.msg_dontwait))
		if r > 0 {
			c.rd_spin_hits++
			return int(r)
		}
		if r == 0 {
			return 0
		}
		e := C.errno
		if e != C.EAGAIN && e != C.EWOULDBLOCK && e != C.EINTR {
			return 0
		}
		if time.sys_mono_now() - t0 >= c.rd_spin_ns {
			return 0
		}
	}
	return 0
}

// out_pop — the first frame on the connection's outbound queue, taken off it
// (the tests read what a turn sent with it)
fn (mut c FsConn) out_pop() ?[]u8 {
	c.oq_mu.lock()
	defer {
		c.oq_mu.unlock()
	}
	if c.oq_at > 0 {
		c.oq.delete_many(0, c.oq_at)
		c.oq_sid.delete_many(0, c.oq_at)
		c.oq_at = 0
	}
	if c.oq.len == 0 {
		return none
	}
	b := c.oq[0]
	sid := c.oq_sid[0]
	c.oq.delete(0)
	c.oq_sid.delete(0)
	c.oq_bytes -= b.len
	if sid >= 0 {
		return fs_frame_for_stream(b, sid)
	}
	return b
}

// fs_writer_image — the octets a writer writes for the frames it took
// (`held`, their stream ids `sids`): one frame sent as it is, is itself;
// otherwise the frames in order in `buf`, each stamped frame's stream id
// written into the copy (fs_stamp_stream)
fn fs_writer_image(held [][]u8, sids []i64, mut buf []u8) []u8 {
	if held.len == 1 && sids[0] < 0 {
		return held[0]
	}
	buf.clear()
	for k, f in held {
		at := buf.len
		buf << f
		if sids[k] >= 0 {
			fs_stamp_stream(mut buf, at, sids[k])
		}
	}
	return buf
}

// fs_stamp_stream writes stream id `sid` into the XSP frame at `at` of `buf`:
// the 8 octets after the version and type octets, big-endian (xsp.md §2)
fn fs_stamp_stream(mut buf []u8, at int, sid i64) {
	v := u64(sid)
	for i in 0 .. 8 {
		buf[at + 2 + i] = u8(v >> (u64(7 - i) * 8))
	}
}

fn fs_reply_locked(mut srv FabricServer, conn_id int, stream i64, payload cx.Node) {
	b := fs_text_frame_bytes('reply', stream, payload) or { return }
	fs_send_locked(mut srv, conn_id, b)
}

fn fs_error_locked(mut srv FabricServer, conn_id int, stream i64, err_node cx.Node) {
	b := fs_text_frame_bytes('error', stream, err_node) or { return }
	fs_send_locked(mut srv, conn_id, b)
}

// ── connection lifecycle ──────────────────────────────────────────────────

// fabric_serve_accept_loop accepts connections until the listener closes
// (svc_install_shutdown_signals closes it after the drain grace) and spawns a
// reader + writer thread per connection — fabric connections are long-lived
// duplex subscriber channels, not request/response turns, so a bounded worker
// pool would cap the subscriber count at the pool size.
pub fn fabric_serve_accept_loop(mut srv FabricServer, server cx.Node, should_stop fn () bool) {
	g_svc_state = voidptr(srv.state)
	srv.state.mark_ready()
	for {
		mut lh := net_mut_handle(server) or { break }
		conn := cxnet.net_accept_real(mut lh)
		if is_err_value(conn) {
			break // listener closed (shutdown) or accept fault
		}
		if should_stop() {
			break
		}
		t_acc := time.sys_mono_now()
		net_id := net_handle_id(conn) or { continue }
		mut h := net_mut_handle(conn) or { continue }
		h.read_deadline_ms = store.xsp_handshake_budget_ms // until M4 (RULED: 1317-h)
		srv.mu.lock()
		srv.next_conn++
		mut c := &FsConn{
			id:        srv.next_conn
			net_id:    net_id
			handle:    h
			open:      true
			last_seen: fs_now_ms()
			created:   fs_now_ms()
		}
		if store.fab_trace_on() {
			c.otr << t_acc
		}
		srv.conns[c.id] = c
		srv.mu.unlock()
		spawn fs_conn_writer(mut srv, mut c)
		spawn fs_conn_reader(mut srv, mut c)
	}
	srv.state.begin_drain()
}

// fs_conn_writer drains the connection's outbound queue onto the socket —
// the ONLY thread that writes this socket, so pushed event frames and replies
// keep their enqueue order. A write fault closes the connection (which
// releases its group assignments → failover, §19.3).
//
// It takes everything queued at once and writes it in one write (one frame
// as it is, more copied into one buffer in order); with nothing queued it
// parks on oq_sem until a send wakes it or teardown closes the queue. A
// writer whose last take was more than one frame — a stream is flowing —
// first lingers up to fs_writer_linger_ns for more (fs_writer_linger), so
// a publisher's burst does not park and wake it every few events; one frame
// (a paced event) parks at once.
fn fs_conn_writer(mut srv FabricServer, mut c FsConn) {
	tr := store.fab_trace_on()
	linger := if srv.writer_linger_ns > 0 { srv.writer_linger_ns } else { fs_writer_linger_ns }
	mut flowing := false
	mut buf := []u8{}
	for {
		if flowing {
			fs_writer_linger(c, linger)
		}
		fs_hand_on_wakes(mut c)
		c.oq_mu.lock()
		c.oq_flight_bytes = 0
		if c.oq_closed {
			c.oq_mu.unlock()
			break // queue closed on connection teardown
		}
		step := fs_writer_step_locked(c)
		if step == .resume {
			// cx-platform-fabric#35: pumps stopped at the byte mark go on —
			// #37: only once the frame they wait for would be admitted
			parked := fs_writer_take_parked_locked(mut c)
			c.oq_mu.unlock()
			fs_pump_resume(mut srv, parked)
			continue
		}
		if step == .idle {
			flowing = false
			c.oq_idle = true
			c.oq_mu.unlock()
			c.oq_sem.wait()
			continue
		}
		mut held, mut sids := fs_writer_take_locked(mut c)
		flowing = held.len > 1
		c.oq_mu.unlock()
		b := unsafe { fs_writer_image(held, sids, mut buf) }
		c.out_writes++
		t0 := time.sys_mono_now()
		if tr && c.otw.len < 4 {
			c.otw << t0
		}
		net_h_write(mut c.handle, b) or {
			srv.mu.lock()
			fs_close_conn_locked(mut srv, c.id)
			srv.mu.unlock()
			fs_drain_pumps(mut srv) // #642: write-fault failover may queue the successor
			break
		}
		if tr {
			eprintln('[fab-trace side=daemon step=conn-write conn=${c.id} bytes=${b.len} write-us=${(time.sys_mono_now() - t0) / 1000} wall-us=${fab_trace_wall_us()}]')
		}
		if buf.cap > fs_write_buf_keep {
			buf = []u8{} // a backlog's coalesced buffer is not kept for the connection's life
		}
		fs_writer_give_back(mut c, mut held, mut sids)
	}
	// an ended writer is handed no more wakes; the share it holds is posted
	c.oq_mu.lock()
	c.oq_gone = true
	c.oq_mu.unlock()
	fs_hand_on_wakes(mut c)
}

// fs_write_take_bytes — the octets a writer takes off its queue for one write
// (a frame above it is a take of its own). An emit's event frame is one array
// on every subscriber's queue; the writer copies what it takes into its own
// buffer to write each frame's stream id (fs_writer_image). Taking everything
// queued, a writer behind its publishers copied its whole backlog — ten
// writers held ten such buffers (239-262 MB at the peak of the 10-publisher
// rate row with batched emit turns, against 20 MB of events, box-p r3x / r4x).
const fs_write_take_bytes = 256 * 1024

// fs_writer_take_locked takes the next frames off connection `c`'s queue for
// one write, at most fs_write_take_bytes of them (at least one frame), with
// their stream ids; none when nothing is queued. Caller holds c.oq_mu.
// oq_flight_bytes is what it took, oq_bytes what is still queued.
fn fs_writer_take_locked(mut c FsConn) ([][]u8, []i64) {
	if c.oq.len - c.oq_at <= 0 {
		c.oq_flight_bytes = 0
		return [][]u8{}, []i64{}
	}
	// what the writer is about to write goes into the same send buffer: the
	// room an inline send saw is no longer the connection's to spend
	c.snd_room = 0
	c.snd_used = 0
	if c.oq_at == 0 && c.oq_bytes <= fs_write_take_bytes {
		held := c.oq
		sids := c.oq_sid
		c.oq = unsafe { c.oq_spare }
		c.oq_sid = unsafe { c.oq_sid_spare }
		c.oq_spare = [][]u8{}
		c.oq_sid_spare = []i64{}
		c.oq_flight_bytes = c.oq_bytes
		c.oq_bytes = 0
		return held, sids
	}
	mut n := 0
	mut bytes := 0
	for c.oq_at + n < c.oq.len {
		l := c.oq[c.oq_at + n].len
		if n > 0 && bytes + l > fs_write_take_bytes {
			break
		}
		bytes += l
		n++
	}
	mut held := [][]u8{cap: n}
	mut sids := []i64{cap: n}
	for k in c.oq_at .. c.oq_at + n {
		held << unsafe { c.oq[k] }
		sids << c.oq_sid[k]
		c.oq[k] = []u8{} // the queue lets go of a frame the writer took
	}
	c.oq_at += n
	if c.oq_at == c.oq.len {
		c.oq = [][]u8{}
		c.oq_sid = []i64{}
		c.oq_at = 0
	}
	c.oq_flight_bytes = bytes
	c.oq_bytes -= bytes
	return held, sids
}

// fs_oq_keep — the frames a queue array the writer gives back may hold
// (32 KiB of places); a larger one, a backlog's, is let go
const fs_oq_keep = 1024

// fs_writer_give_back hands connection `c` the queue arrays its writer took
// (`held`, `sids`) once their frames are written: emptied — no frame the
// writer wrote stays held by a place in them — they are the queue's own if
// nothing was queued since, else its arrays at the writer's next take.
// Arrays above fs_oq_keep places are let go.
fn fs_writer_give_back(mut c FsConn, mut held [][]u8, mut sids []i64) {
	if held.cap == 0 || held.cap > fs_oq_keep || sids.cap < held.cap {
		return
	}
	unsafe { vmemset(held.data, 0, held.len * int(sizeof([]u8))) }
	held.trim(0)
	sids.trim(0)
	c.oq_mu.lock()
	if c.oq.cap == 0 && c.oq_sid.cap == 0 && c.oq_at == 0 {
		c.oq = unsafe { held }
		c.oq_sid = unsafe { sids }
	} else if c.oq_spare.cap == 0 {
		c.oq_spare = unsafe { held }
		c.oq_sid_spare = unsafe { sids }
	}
	c.oq_mu.unlock()
}

// fs_writer_take — fs_writer_take_locked under the connection's queue lock
fn fs_writer_take(mut c FsConn) ([][]u8, []i64) {
	c.oq_mu.lock()
	held, sids := fs_writer_take_locked(mut c)
	c.oq_mu.unlock()
	return held, sids
}

// fs_wait_sent waits up to `ms` for the connection's writer to have sent
// every queued frame (a refusal that must reach the peer before the close)
fn fs_wait_sent(c &FsConn, ms i64) {
	t0 := time.sys_mono_now()
	for {
		if (c.oq.len <= c.oq_at && c.oq_flight_bytes == 0) || c.oq_closed || c.oq_gone {
			return
		}
		if time.sys_mono_now() - t0 >= ms * 1_000_000 {
			return
		}
		time.sleep(1 * time.millisecond)
	}
}

// fs_writer_linger_ns — how long a writer whose last take was a flowing
// stream (more than one frame) waits for more before it parks: a 1 KB event
// to 10 subscribers costs the publisher's reader ~25 us, so a burst's next
// events land inside it and no send has to wake the writer
const fs_writer_linger_ns = i64(50_000)

// fs_writer_linger waits up to `ns` for a frame on the connection's queue
// (or its teardown), yielding the core between looks; the look is a hint
// read without oq_mu — the writer takes the queue under it right after
fn fs_writer_linger(c &FsConn, ns i64) {
	t0 := time.sys_mono_now()
	for {
		if c.oq.len > c.oq_at || c.oq_closed {
			return
		}
		if time.sys_mono_now() - t0 >= ns {
			return
		}
		C.sched_yield()
	}
}

#include <sched.h>

fn C.sched_yield() int

// fs_write_buf_keep — the coalesced write buffer a writer keeps between writes;
// a larger one (a backlog up to fs_out_cap_bytes) is let go after its write
const fs_write_buf_keep = 1024 * 1024

// fs_lead_bytes — the octets queued and in its writer's hands at which a
// connection is far behind the reader that feeds it; fs_lead_wait_ns — how
// long that reader waits for it to come under half of that; fs_lead_skip_ns
// — how long nobody waits for a connection a wait ran out on
const fs_lead_bytes = 512 * 1024
const fs_lead_wait_ns = i64(2_000_000)
const fs_lead_skip_ns = i64(20_000_000)

// fs_wait_lead lets connection `lead` catch up with the reader whose turn
// just sent to it (no lock held): the reader waits, yielding the core, until
// the octets queued for `lead` and in its writer's hands are under half of
// fs_lead_bytes, at most fs_lead_wait_ns (cx-platform-fabric#11). A daemon
// that reads its publishers faster than its subscribers take their events
// only moves the backlog into its own queues — with ten publishers the whole
// 20,000-event row stood there (263 MB at the peak against NATS core's 34,
// box-p r2x), and the row ends at the last subscriber's last receipt either
// way. A connection that is still behind when the wait runs out is slow, not
// late: nobody waits for it for fs_lead_skip_ns, so a subscriber that reads
// slowly or not at all costs a publisher at most fs_lead_wait_ns in every
// fs_lead_skip_ns and never holds it; its queue grows to the wedged bound
// (fs_out_cap_bytes) as before. A windowed subscription at zero credits is
// sent nothing and is never waited for (fabric.md §12).
fn fs_wait_lead(mut srv FabricServer, mut lead FsConn) {
	t0 := time.sys_mono_now()
	if t0 < lead.lead_skip_until {
		return
	}
	lead.oq_mu.lock()
	q0 := lead.oq_bytes + lead.oq_flight_bytes
	lead.oq_mu.unlock()
	if q0 <= fs_lead_bytes {
		return
	}
	if q0 > srv.lead_peak {
		srv.lead_peak = q0 // a statistic: two readers may write it at once
	}
	for {
		C.sched_yield()
		lead.oq_mu.lock()
		q := lead.oq_bytes + lead.oq_flight_bytes
		gone := lead.oq_closed
		lead.oq_mu.unlock()
		if gone || q <= fs_lead_bytes / 2 {
			return
		}
		now := time.sys_mono_now()
		if now - t0 >= fs_lead_wait_ns {
			lead.lead_skip_until = now + fs_lead_skip_ns
			return
		}
	}
}

// fs_emit_batch_max — the scanned emits a reader holds for one take of srv.mu
const fs_emit_batch_max = 64

// fs_emit_batch_locked runs the turns of the scanned emits in `batch`, in
// order, and empties it (caller holds srv.mu); a turn that closes the
// connection ends the batch — the emits behind it have no turn, as a frame
// read after the close had none
fn fs_emit_batch_locked(mut srv FabricServer, mut c FsConn, mut batch []FsPre) {
	if batch.len == 0 {
		return
	}
	// cx-platform-fabric#11: the batch's replies are one array, queued with
	// one push (srv.racc) — each was two pushes of its own under the queue's
	// lock
	srv.racc_conn = c
	if batch.len > 1 && batch[0].reply.len > 0 {
		srv.racc = []u8{cap: batch.len * batch[0].reply.len}
	}
	for pre in batch {
		if !c.open {
			break
		}
		fs_emit_scanned_locked(mut srv, mut c, pre)
	}
	fs_flush_replies_locked(mut srv)
	srv.racc_conn = unsafe { nil }
	batch.clear()
}

// fs_reader_run_batch gives a reader's batched emits their turns when no
// frame's turn follows them: one take of srv.mu, the wakes posted and the
// queued deliveries run after it
fn fs_reader_run_batch(mut srv FabricServer, mut c FsConn, mut batch []FsPre) {
	srv.mu.lock()
	srv.turn_locks++
	srv.wake_defer = true
	fs_emit_batch_locked(mut srv, mut c, mut batch)
	srv.wake_defer = false
	mut wakes := fs_take_wakes_locked(mut srv)
	pumps := srv.pump_q.len > 0
	srv.mu.unlock()
	fs_post_wakes(mut wakes)
	if pumps {
		fs_drain_pumps(mut srv)
	}
}

// fs_conn_reader is the connection's inbound loop: frames dispatch under the
// server lock; idle ticks poll shutdown and enforce the handshake budget.
fn fs_conn_reader(mut srv FabricServer, mut c FsConn) {
	mut why := 'loop end'
	null_text := render_canonical(bus_null())
	// cx-platform-fabric#11: scanned emits whose turns wait for the frames
	// buffered behind them (fs_emit_batch_max at most), run under one take
	// of srv.mu with the last of them
	mut batch := []FsPre{}
	// the names this connection's scanned emits read (FsNames)
	mut names := FsNames{}
	if c.otr.len == 1 {
		c.otr << time.sys_mono_now() // reader start (#33 slice D)
	}
	for {
		// the frame where it stands in the read buffer: the scan keeps nothing
		// of it; the general path decodes a copy
		st, raw := fs_read_frame_view(mut c, srv.cfg.max_frame_bytes)
		if st != .frame && batch.len > 0 {
			// the frame buffered behind the batch was no frame (an unknown
			// version, a payload above the bound): the emits read before
			// it still have their turns
			fs_reader_run_batch(mut srv, mut c, mut batch)
		}
		match st {
			.idle {
				if store.svc_shutdown_requested() {
					why = 'shutdown requested'
					break
				}
				srv.mu.lock()
				alive := c.open
				expired := !c.established
					&& fs_now_ms() - c.created > srv.cfg.handshake_ms
				srv.mu.unlock()
				if !alive || expired {
					why = if !alive { 'connection closed elsewhere' } else { 'handshake budget ${srv.cfg.handshake_ms} ms spent before attach' }
					break
				}
				continue
			}
			.closed {
				why = 'peer closed the socket'
				if c.big_len > 0 {
					// RULED: FRAME-1: the frame above the bound is answered on its
					// stream with a named refusal and logged, then the connection
					// closes (the rest of the frame is never read)
					why = 'a frame payload of ${c.big_len} octets is above max-frame-bytes ${srv.cfg.max_frame_bytes}'
					eprintln('cx fabric-serve: connection ${c.id}: refused (CXER4939 E_FABRIC_FRAME_TOO_LARGE) ${why}')
					srv.mu.lock()
					fs_error_locked(mut srv, c.id, c.big_stream, mk_err_attrs(fab_err_frame_too_large,
						'E_FABRIC_FRAME_TOO_LARGE: a frame payload of ${c.big_len} octets is above this daemon\'s max-frame-bytes ${srv.cfg.max_frame_bytes} (not retried)',
						[bus_attr_int('size', c.big_len), bus_attr_int('bound', srv.cfg.max_frame_bytes)]))
					srv.mu.unlock()
					fs_wait_sent(c, 2000)
				}
				break
			}
			.frame {
				tr := store.fab_trace_on()
				t_read := time.sys_mono_now()
				if tr && c.otr.len > 0 && c.otr.len < 12 {
					c.otr << t_read // an open's frame in (#33 slice D)
				}
				// cx-platform-fabric#11: a paced flow's reader looks for the
				// next frame before it parks (fs_reader_spin_ns)
				c.rd_spin_ns = fs_reader_spin_for(srv, c.rd_prev_ns, t_read)
				c.rd_prev_ns = t_read
				// cx-platform-fabric#11: an established connection's emit of
				// the scan's shape is read from the frame's octets — no
				// decode of the frame, no parse, no render
				// cx-platform-fabric#11: a subscribe / unsubscribe frame is
				// decoded and parsed on a thread of its own (fs_side_read),
				// and its turn runs on one (fs_side_turn)
				side := c.established && fs_side_verb(raw)
				mut pre := if c.established && !side { fs_pre_scan_emit_in(raw, null_text, mut names) } else { FsPre{} }
				mut fe := cx.Element{}
				if side {
					sd := fs_side_read(raw)
					if sd.st == 1 {
						why = 'frame of ${raw.len} bytes did not decode to an element'
						break
					}
					if sd.st != 0 {
						why = 'frame of ${raw.len} bytes decoded to [${sd.fe.name}], not [frame]'
						break
					}
					fe = sd.fe
					pre = sd.pre
				} else if !pre.scanned {
					node := xsp_decode_at(raw.clone(), 0)
					if !node.is_element() {
						why = 'frame of ${raw.len} bytes did not decode to an element'
						break
					}
					fe = *node.element()
					if fe.name != 'frame' {
						why = 'frame of ${raw.len} bytes decoded to [${fe.name}], not [frame]'
						break // a decode err element: broken framing, tear down
					}
					// cx-platform-fabric#11: an established connection's text
					// request is parsed here, before srv.mu (only this reader
					// sets c.established, in its own attach turn)
					if c.established {
						pre = fs_pre_parse(fe)
					}
				}
				t_decoded := time.sys_mono_now()
				// cx-platform-fabric#25 (the same defect as cx-platform-store#192): a
				// ping on an attached connection is answered here, off srv.mu. Every
				// client that waits on an answer pings at a third of the window
				// (xsp.md §5.1); taken as locked turns, those pings kept srv.mu busy
				// ahead of the liveness sweeper and a writer resume (an unfair lock —
				// the store daemon's box-p trace 8c554bcf: the sweeper waited 5.4-6.9 s
				// for srv.mu, a paced stream hung 30 s with 286 pings in the wait). A
				// pong touches nothing srv.mu guards: it goes on the connection's own
				// outbound queue (oq_mu) and the ping stamps last_seen. Emits batched
				// ahead of it keep their turn first (batch); a full outbound queue,
				// or a queue whose writer ended, takes the locked path (wedged: closed)
				if c.established && !side && !pre.scanned && batch.len == 0
					&& el_attr_str(fe, 'type') == 'ping' && fs_pong_offlock(mut c, fe) {
					continue
				}
				// cx-platform-fabric#11: a scanned emit with another whole
				// frame already buffered behind it waits for that frame's
				// turn — a burst's emits take srv.mu once a batch, not once
				// an emit (ten publishers' readers handed the lock to each
				// other 320,000 times a second at NATS core's rate)
				if pre.scanned && batch.len < fs_emit_batch_max
					&& fs_frame_buffered_at(c.handle, c.rd_at) {
					batch << pre
					continue
				}
				srv.mu.lock()
				srv.turn_locks++
				if tr {
					// a slow lock acquire here is CROSS-CONNECTION sequencer
					// contention (another conn's verb turn holds srv.mu) —
					// only notable waits print, the quiet path stays quiet.
					lock_us := (time.sys_mono_now() - t_decoded) / 1000
					if lock_us >= 100 {
						eprintln('[fab-trace side=daemon step=dispatch-wait conn=${c.id} bytes=${raw.len} decode-us=${(t_decoded - t_read) / 1000} lock-wait-us=${lock_us} wall-us=${fab_trace_wall_us()}]')
					}
				}
				if !c.open {
					srv.mu.unlock()
					why = 'connection closed before dispatch'
					break
				}
				c.last_seen = fs_now_ms()
				more := fs_frame_buffered_at(c.handle, c.rd_at)
				srv.wake_defer = true
				srv.inline_ok = !more && batch.len == 0
				srv.lead_bytes = 0
				srv.lead_conn = unsafe { nil }
				fs_emit_batch_locked(mut srv, mut c, mut batch)
				if !c.open {
					// a batched emit's turn closed the connection (its own
					// outbound queue wedged): no turn for the frames after it
					srv.wake_defer = false
					srv.inline_ok = false
					mut held := fs_take_wakes_locked(mut srv)
					srv.mu.unlock()
					fs_post_wakes(mut held)
					fs_drain_pumps(mut srv)
					why = 'connection closed before dispatch'
					break
				}
				if pre.scanned {
					fs_emit_scanned_locked(mut srv, mut c, pre)
				} else {
					fs_reader_turn_pre_locked(mut srv, mut c, fe, pre)
				}
				srv.wake_defer = false
				srv.inline_ok = false
				// cx-platform-fabric#11: a connection this turn sent to that
				// is far behind (fs_lead_bytes) is waited for below, so its
				// writer's wake is posted now, not held for the burst's end
				mut lead := srv.lead_conn
				if srv.lead_bytes <= fs_lead_bytes || isnil(lead) || lead.id == c.id {
					lead = unsafe { nil }
				}
				mut wakes := if more && isnil(lead) { []&FsConn{} } else { fs_take_wakes_locked(mut srv) }
				// cx-platform-fabric#11: whether a delivery or a rotation is
				// queued is read here, under the turn's lock — the drains
				// each took srv.mu again to find their queue empty, three
				// takes a frame of the lock every publisher's turn waits on.
				// Whoever queues one under srv.mu drains it once it lets go
				// (a verb turn here, the sweepers, a follower), so a turn
				// that leaves both queues empty owes neither.
				pumps := srv.pump_q.len > 0
				rotations := srv.rotate_q.len > 0
				srv.mu.unlock()
				fs_post_wakes(mut wakes)
				// #642: run the deliveries this verb turn queued — journal
				// read + render happen out here, never under srv.mu.
				if pumps {
					fs_drain_pumps(mut srv)
				}
				// #640: run any queued mount rotation (the heavy tail copy)
				// with the sequencer lock released.
				if rotations {
					fs_drain_rotations(mut srv)
				}
				if !isnil(lead) {
					fs_wait_lead(mut srv, mut lead)
				}
			}
		}
	}
	if store.fab_trace_on() || !c.established {
		// cx-platform-fabric#13: a connection that ends before attach ends
		// with a stated cause, never silently.
		eprintln('[fab-trace side=daemon step=conn-end conn=${c.id} established=${c.established} why="${why}" wall-us=${fab_trace_wall_us()}]')
	}
	srv.mu.lock()
	fs_flush_wakes_locked(mut srv) // wakes held for a frame this reader never read
	fs_close_conn_locked(mut srv, c.id)
	srv.mu.unlock()
	fs_drain_pumps(mut srv) // teardown failover may queue the successor
}

// g_fs_attach_turn_tid — the thread that ran the last attach turn
// (fabric_attach_turn_test.v reads it; written twice a connection).
__global (
	g_fs_attach_turn_tid u64
)

// fs_reader_turn_locked runs one inbound frame's verb turn for the
// connection's reader (caller holds srv.mu). Before attach the turn runs on a
// thread of its own that ends with it, the reader waiting (cx-platform-fabric#11):
// the attach turns (the \$xsp-auth calculus, the session layer's attach
// verification) are the deepest a connection ever runs, and the reader thread
// lives as long as the connection — run there, the stack pages they touched
// stay resident for its whole life (64 KB a reader against 16 KB a writer at
// 110 connections). Order and locking are unchanged: the reader holds srv.mu
// for the turn and reads no frame until it is done.
fn fs_reader_turn_locked(mut srv FabricServer, mut c FsConn, fe cx.Element) {
	fs_reader_turn_pre_locked(mut srv, mut c, fe, FsPre{})
}

// fs_reader_turn_pre_locked — fs_reader_turn_locked handed the frame's
// request as its reader parsed it before taking srv.mu (fs_pre_parse; an
// FsPre{} the turn parses itself)
fn fs_reader_turn_pre_locked(mut srv FabricServer, mut c FsConn, fe cx.Element, pre FsPre) {
	if c.established && !pre.side {
		fs_dispatch_pre_locked(mut srv, mut c, fe, pre)
		return
	}
	if c.established {
		t := spawn fs_side_turn(mut srv, mut c, fe, pre)
		t.wait()
		return
	}
	t := spawn fs_attach_turn(mut srv, mut c, fe)
	t.wait()
}

// The side turns (cx-platform-fabric#11). A subscriber's connection runs two
// turns of the general path in its life, its subscribe and its unsubscribe,
// and its reader thread lives as long as the connection: the decode of those
// frames, the parse of their requests and the turns, run on the reader, left
// it holding a span of its own in every size class they touched for that
// whole life (box-p, the collector's trace: 1,844 one-page spans carved in the
// one cycle 100 connections subscribed in; 8 MB resident with 110 connections
// attached, 20 MB once 100 of them held a subscription). Both are read and
// run on a thread of their own that ends with them, as the attach turns are
// (fs_reader_turn_locked): the spans that thread took go back with it and the
// next one takes them again. Order and locking are unchanged — the reader
// waits for the read, holds srv.mu for the turn and reads no frame until it
// is done. The cost is two threads a subscribe; every other frame (an emit,
// a publish, a fetch, an ack) runs on its reader as before.

// fabric_serve_gc_pacing asks the collector, at the daemon's start, for a
// headroom that does not scale with the threads that allocated since its
// last cycle (cx-platform-fabric#11), unless the operator set
// VGC_HEADROOM_PER_THREAD in the environment; whether the scaling is on is
// answered (false on a build without this collector). The scaling is a grace
// for threads that each build a working set; this daemon's allocating
// threads are its publishers' readers and what one allocates is an event
// frame, garbage once its subscribers hold it — ten publishers took the
// headroom from 8 MB to 113 - 172 MB (box-p r2, the collector's trace), and
// the resident set under them to 55 - 65 MB against NATS core's 37 - 48.
// fs_gc_headroom_cap — the collector's headroom cap the daemon asks for
const fs_gc_headroom_cap = u64(8 * 1024 * 1024)

pub fn fabric_serve_gc_pacing() bool {
	$if vgc ? {
		if C.getenv(c'VGC_HEADROOM_PER_THREAD') == unsafe { nil } {
			vgc_headroom_per_thread = false
		}
		// the headroom's cap (the runtime's is 64 MB): under ten publishers
		// the headroom doubled from 8 to 16 MB and on, and the heap grew by
		// that much garbage a cycle (box-p r3: the scaling off alone left the
		// peak at 52 MB against 53; with the cap at 8 MB it read 41, the
		// rates and the bursts as before)
		if C.getenv(c'VGC_HEADROOM_MB') == unsafe { nil } {
			vgc_headroom_cap = fs_gc_headroom_cap
		}
		return vgc_headroom_per_thread
	}
	return false
}

// fs_hosted_headroom — the collector's pinned headroom in a fabric-serve that
// hosts its store daemon (one process a node, fabric.md §10.1)
const fs_hosted_headroom = u64(2 * 1024 * 1024)

// fs_hosted_gc_percent — the collector's GOGC term in a fabric-serve that hosts
// its store daemon (one process a node, fabric.md §10.1)
const fs_hosted_gc_percent = 50

// fabric_serve_hosted_gc_percent lowers the GOGC term of a fabric-serve that
// hosts its store daemon to fs_hosted_gc_percent (cx-platform-fabric#5 peak
// memory), unless the operator set VGC_GC_PERCENT. With the headroom pinned at
// fs_hosted_headroom the goal is still the marked set plus marked x GOGC / 100
// (several allocating threads keep Go's 100): g1's leader at 3x1 marked 6 MB and
// paced to 12-13 MB, 32-33 MB a node; at 50, 27 MB at the same rate (box-p arm64;
// 25 read 27 too, at a third of the rate). Answers the term (0 on a build without
// this collector).
pub fn fabric_serve_hosted_gc_percent() int {
	$if vgc ? {
		if C.getenv(c'VGC_GC_PERCENT') == unsafe { nil } {
			gc_set_percent(fs_hosted_gc_percent)
		}
		return gc_gc_percent()
	}
	return 0
}

// fabric_serve_hosted_gc_pacing paces the one heap of a fabric-serve that
// hosts its store daemon for the store's shape as well (cx-platform-fabric#5
// peak memory): 27-45 threads, a few allocating a cycle over a live set of
// 4-5 MB. The collector's stash batch, scaled by the live threads, stranded
// 11-12 MB of free spans, and its adaptive headroom paced 4 MB live to
// 13-16 MB; so the daemon keeps the one-thread batch (unless the operator set
// VGC_POOL_BATCH_THREADS) and pins the headroom at fs_hosted_headroom (unless
// VGC_NEXT_GC_MB or VGC_HEADROOM_MB is set). Answers whether the batch still
// scales and the pinned headroom (0: adapting; both false / 0 on a build
// without this collector). x86, 3x1, one process a node: 39-40 MB a node
// before, 27 after, the rate the same.
pub fn fabric_serve_hosted_gc_pacing() (bool, u64) {
	$if vgc ? {
		if C.getenv(c'VGC_POOL_BATCH_THREADS') == unsafe { nil } {
			vgc_tpool_batch_threads = 0
		}
		if C.getenv(c'VGC_NEXT_GC_MB') == unsafe { nil } && C.getenv(c'VGC_HEADROOM_MB') == unsafe { nil } {
			// what VGC_NEXT_GC_MB does at the runtime's start: a fixed trigger
			// headroom, the ceiling base too so it is never clamped below itself
			vgc_base_floor = fs_hosted_headroom
			vgc_headroom = fs_hosted_headroom
			vgc_headroom_min = fs_hosted_headroom
			vgc_headroom_pinned = true
		}
		return vgc_tpool_batch_threads != 0, if vgc_headroom_pinned { vgc_headroom } else { u64(0) }
	}
	return false, u64(0)
}

// g_fs_side_turn_tid — the thread that ran the last side turn
// (fabric_side_turn_test.v reads it)
__global (
	g_fs_side_turn_tid u64
)

// FsSide — a side frame as fs_side_read read it: st 0 with the frame and its
// parsed request (pre.side set), 1 no element, 2 an element that is no frame
struct FsSide {
mut:
	st  int
	fe  cx.Element
	pre FsPre
}

// fs_side_verb — whether the frame at `raw` (fs_read_frame_view's octets) is
// a text request with no frame principal whose payload opens [subscribe or
// [unsubscribe: read from the octets, nothing made (xsp.md §2: version, type,
// stream (8), flags, principal length (2), payload length (4), the payload)
fn fs_side_verb(raw []u8) bool {
	if raw.len < 17 + 11 || raw[0] != code.xsp_version || raw[1] != 1 || raw[10] != 0 || raw[11] != 0
		|| raw[12] != 0 {
		return false
	}
	p := unsafe { &u8(raw.data) + 17 }
	n := raw.len - 17
	return fs_octets_open(p, n, '[subscribe ') || fs_octets_open(p, n, '[unsubscribe ')
}

fn fs_octets_open(p &u8, n int, lit string) bool {
	if n < lit.len {
		return false
	}
	return unsafe { C.memcmp(p, lit.str, lit.len) } == 0
}

// fs_side_read decodes a side frame and parses its request on a thread of
// its own, the caller (the connection's reader) waiting
fn fs_side_read(raw []u8) &FsSide {
	mut sd := &FsSide{}
	t := spawn fs_side_decode(raw, mut sd)
	t.wait()
	return sd
}

fn fs_side_decode(raw []u8, mut sd FsSide) {
	node := xsp_decode_at(raw.clone(), 0)
	if !node.is_element() {
		sd.st = 1
		return
	}
	sd.fe = *node.element()
	if sd.fe.name != 'frame' {
		sd.st = 2
		return
	}
	sd.pre = fs_pre_parse(sd.fe)
	sd.pre.side = true
}

fn fs_side_turn(mut srv FabricServer, mut c FsConn, fe cx.Element, pre FsPre) {
	g_fs_side_turn_tid = sync.thread_id()
	c.side_turns++
	fs_dispatch_pre_locked(mut srv, mut c, fe, pre)
}

fn fs_attach_turn(mut srv FabricServer, mut c FsConn, fe cx.Element) {
	g_fs_attach_turn_tid = sync.thread_id()
	fs_dispatch_locked(mut srv, mut c, fe)
}

// fs_close_conn_locked tears one connection down (idempotent; caller holds
// srv.mu): deactivate its subscriptions, release its group assignments, and
// fail the streams over to a live group sibling — the successor resumes from
// the last COMMITTED offset, redelivering exactly the uncommitted tail.
fn fs_close_conn_locked(mut srv FabricServer, conn_id int) {
	mut c := srv.conns[conn_id] or { return }
	if !c.open {
		return
	}
	c.open = false
	c.oq_mu.lock()
	c.oq_closed = true
	c.oq_mu.unlock()
	c.oq_sem.post()
	net_close_id(c.net_id)
	mut freed := []string{}
	mut dead := []int{}
	for sid, mut s in srv.subs {
		if s.conn_id != conn_id {
			continue
		}
		s.active = false
		dead << sid
		if s.group != '' {
			key := fs_assign_key(s.tenant, s.stream, s.group)
			if (srv.assigns[key] or { -1 }) == sid {
				srv.assigns.delete(key)
				freed << key
			}
		}
	}
	for sid in dead {
		srv.subs.delete(sid)
	}
	fs_subs_moved_locked(mut srv)
	// §12.1: death frees the connection's responder registrations and fails
	// its pending calls LOUDLY — a requester never waits out the timeout on a
	// responder the server already knows is gone.
	mut dead_resp := []int{}
	for rid, r in srv.resp {
		if r.conn_id == conn_id {
			dead_resp << rid
		}
	}
	for rid in dead_resp {
		r := srv.resp[rid] or { continue }
		srv.resp_chan.delete('${r.tenant}/${r.label}')
		srv.resp.delete(rid)
	}
	mut dead_pend := []i64{}
	for corr, p in srv.pending {
		if p.responder_conn == conn_id || p.requester_conn == conn_id {
			dead_pend << corr
		}
	}
	srv.conns.delete(conn_id)
	for corr in dead_pend {
		p := srv.pending[corr] or { continue }
		srv.pending.delete(corr)
		if p.responder_conn == conn_id && p.requester_conn != conn_id {
			fs_error_locked(mut srv, p.requester_conn, p.requester_stream, mk_err(fab_err_no_responder,
				'E_FABRIC_NO_RESPONDER: the responder connection died with this call in flight'))
		}
	}
	for key in freed {
		fs_failover_locked(mut srv, key, -1)
	}
}

// fs_sub_live_locked — a subscription is a LIVE sibling when its connection
// has sent a frame inside the liveness window (fabric.md §13: failover on a
// missed window happens "when a live sibling waits").
fn fs_sub_live_locked(srv &FabricServer, s &FsSub, now i64) bool {
	c := srv.conns[s.conn_id] or { return false }
	return now - c.last_seen <= srv.cfg.liveness_ms
}

// fs_failover_locked hands a freed (tenant,stream,group) assignment to the
// lowest-id active subscription in that group — excluding `deposed_sid` (a
// liveness-window deposal must not hand the stream straight back to the
// stale holder; pass -1 for death-failover, where the dead subs are already
// gone) — and pumps it from the committed offset (§19.3: the successor
// resumes from the last committed offset). A liveness deposal hands it to a
// LIVE sibling only: the sweeper deposed the holder because one waits, and a
// stale successor would be deposed on the next sweep and hand the tail on
// again — two silent consumers trading the stream every 250 ms (#1726).
fn fs_failover_locked(mut srv FabricServer, key string, deposed_sid int) {
	parts := key.split('\x00')
	if parts.len != 3 {
		return
	}
	tenant, stream, group := parts[0], parts[1], parts[2]
	now := fs_now_ms()
	mut best := -1
	for sid, s in srv.subs {
		if sid != deposed_sid && s.active && s.tenant == tenant && s.stream == stream
			&& s.group == group && (deposed_sid < 0 || fs_sub_live_locked(srv, s, now)) {
			if best == -1 || sid < best {
				best = sid
			}
		}
	}
	if best == -1 {
		return
	}
	srv.assigns[key] = best
	mut s := srv.subs[best] or { return }
	mount := srv.mounts[tenant] or { return }
	if mount.placed {
		// §10.1: the tenure stream's head names the committed offset
		if t := srv.tenures[key] {
			s.committed = t.offset
		}
	} else {
		j, _, jok := store.jrn_get_open(mount.journal_elem)
		if jok {
			s.committed = fab_load_committed(j, stream, group)
		}
	}
	s.cursor = s.committed + 1
	s.inflight = []i64{}
	s.counted = false // a new tenure's redelivery is a new §9.1 attempt
	s.charged = 0
	fs_pump_request_locked(mut srv, best)
}

// fabric_liveness_sweeper enforces the §19.3 liveness window: an assignment
// holder whose connection has sent nothing (ack/ping/any frame) for the
// window loses the assignment IF a live group sibling is waiting — no
// competitor, no churn. Runs until shutdown.
pub fn fabric_liveness_sweeper(mut srv FabricServer) {
	for {
		if store.svc_shutdown_requested() {
			return
		}
		time.sleep(250 * time.millisecond)
		now := fs_now_ms()
		srv.mu.lock()
		mut stale := []string{}
		for key, sid in srv.assigns {
			s := srv.subs[sid] or {
				stale << key
				continue
			}
			c := srv.conns[s.conn_id] or {
				stale << key
				continue
			}
			if now - c.last_seen <= srv.cfg.liveness_ms {
				continue
			}
			// missed window: reassign only when a LIVE sibling is ready to take
			// over (§13: "when a live sibling waits") — an active subscription
			// whose own connection is silent past the window is not one (#1726).
			mut sibling := false
			for osid, o in srv.subs {
				if osid != sid && o.active && o.tenant == s.tenant && o.stream == s.stream
					&& o.group == s.group && fs_sub_live_locked(srv, o, now) {
					sibling = true
					break
				}
			}
			if sibling {
				stale << key
			}
		}
		for key in stale {
			sid := srv.assigns[key] or { continue }
			srv.assigns.delete(key)
			// the deposed holder's subscription stays live (it may win the
			// stream back on a LATER failover by heartbeating); only the
			// assignment moves, and never straight back to the stale holder.
			if mut old := srv.subs[sid] {
				old.inflight = []i64{}
			}
			fs_failover_locked(mut srv, key, sid)
		}
		// §12.1 pending-call expiry: an unanswered call past
		// request-timeout-ms fails loudly to its requester (CXER4934).
		mut expired := []i64{}
		for corr, p in srv.pending {
			if now - p.created > srv.cfg.request_timeout_ms {
				expired << corr
			}
		}
		for corr in expired {
			p := srv.pending[corr] or { continue }
			srv.pending.delete(corr)
			fs_error_locked(mut srv, p.requester_conn, p.requester_stream, mk_err(fab_err_req_timeout,
				'E_FABRIC_REQUEST_TIMEOUT: no reply within ${srv.cfg.request_timeout_ms} ms'))
		}
		srv.mu.unlock()
		fs_drain_pumps(mut srv) // #642: failovers above queue the successor's delivery
	}
}

// ── dispatch ──────────────────────────────────────────────────────────────

fn fs_dispatch_locked(mut srv FabricServer, mut c FsConn, fe cx.Element) {
	fs_dispatch_pre_locked(mut srv, mut c, fe, FsPre{})
}

// FsPre — a text request frame's payload, parsed by the connection's reader
// before it takes srv.mu (cx-platform-fabric#11: cx.parse of the request was
// ~28 % of the publisher's reader thread on the rate rows, all of it under the
// sequencer lock every other connection's turn waits on). done: the frame is a
// text request whose payload is a string and the parse ran; ok: it parsed (doc),
// else err is the parse's message — what the turn's own cx.parse returns.
//
// For an emit with a value the reader also renders, before the lock, the
// event frame for the publisher's label at no drops (stream 0; the fan-out
// gives each subscriber its own stream id) and the null reply on the
// request's stream (render_canonical of the event was ~12 % of the
// publisher's reader thread, under the lock ten publishers take in turn).
struct FsPre {
	done bool
	ok   bool
	// the parsed request (done && ok), by reference: an FsPre is copied into
	// its reader's batch and out again for its turn (cx-platform-fabric#11)
	doc &cx.Document = unsafe { nil }
	err string
mut:
	ev_label string
	ev_frame []u8
	reply    []u8
	// the emit scan (fs_pre_scan_emit): the frame was an emit the reader read
	// from its octets, with no decode of the frame and no parse of the request
	scanned bool
	stream  i64
	// the frame was a subscribe / unsubscribe its reader had read on a thread
	// of its own (fs_side_read): its turn runs on one too (fs_side_turn)
	side bool
	// the scanned value: its canonical text is the val_len octets at val_at
	// of ev_frame, its head name val_head; no node is made of it
	// (fs_pre_value makes one for whoever needs it)
	val_at   int
	val_len  int
	val_head string
}

// fs_pre_value — the node of a scanned emit's value, made from its text
fn fs_pre_value(pre &FsPre) ?cx.Node {
	return fab_value_of_text(pre.ev_frame, pre.val_at, pre.val_len)
}

// fs_pre_parse parses a text request frame's payload with no server state
// (an FsPre{} for any other frame: the turn answers it as before)
// g_fs_pre_parses — request payloads the reader parsed whole (fabric_publish_scan_test.v)
__global g_fs_pre_parses = i64(0)

fn fs_pre_parse(fe cx.Element) FsPre {
	if fe.name != 'frame' || el_attr_str(fe, 'type') != 'request'
		|| el_attr_str(fe, 'binary') == 'true' {
		return FsPre{}
	}
	payload := xsp_payload_value(fe) or { return FsPre{} }
	if !payload.is_scalar_node() || !payload.scalar_value().is_string() {
		return FsPre{}
	}
	text := arg_string(payload) or { return FsPre{} }
	// a publish of the scan's shape is read with no parse (fabric_publish_scan.v)
	if sdoc := fs_scan_publish(text) {
		return FsPre{
			done: true
			ok:   true
			doc:  sdoc
		}
	}
	g_fs_pre_parses++
	doc := cx.parse(text) or {
		return FsPre{
			done: true
			err:  err.msg()
		}
	}
	mut pre := FsPre{
		done: true
		ok:   true
		doc:  &cx.Document{
			prolog:   doc.prolog
			doctype:  doc.doctype
			elements: doc.elements
		}
	}
	if doc.elements.len == 1 && doc.elements[0].is_element() {
		req := doc.elements[0].element()
		if req.name == 'emit' {
			fs_pre_render_emit(mut pre, req, el_attr_str(fe, 'stream').i64())
		}
	}
	return pre
}

// fs_pre_render_emit renders an emit's event frame and null reply into `pre`
// (nothing for an emit with no channel or no value: the turn refuses it)
fn fs_pre_render_emit(mut pre FsPre, req cx.Element, stream i64) {
	label := req.attr('channel')
	value := fs_emit_value(req) or { return }
	if label == '' {
		return
	}
	pre.ev_frame = fs_text_frame_bytes('event', 0, fs_event_payload(label, 0, value)) or {
		return
	}
	pre.ev_label = label
	pre.reply = fs_text_frame_bytes('reply', stream, bus_null()) or { []u8{} }
}

// ── the emit scan (cx-platform-fabric#11) ──────────────────────────────────
//
// An emit's request is read three times on the general path: the frame is
// decoded to a [frame …] element (xsp_decode_at), its payload text is parsed
// (cx.parse) and the value is rendered back to canonical text for the event
// frame (render_canonical) — on the rate rows each a 1 KB walk, and with the
// frames' strings ~20 us an event on the publisher's reader, against NATS
// core's ~7 us for the whole event (box-p r9x: 43k events/s against 139k).
//
// fs_pre_scan_emit reads the request once, from the frame's octets. It takes
// ONLY this shape, byte for byte, and answers an FsPre{} (the general path)
// for anything else:
//
//   [emit channel=Q [value E]]
//   E = [name( aname=Q)*( E)*]         names [a-z][a-z0-9-]*
//   Q = "plain*" | 'plain*'            plain: fs_scan_plain_byte
//
// one space where a space stands, nothing before or after. A plain byte is
// printable ASCII with no meaning inside a quoted value to the reader (no
// quote, no backslash: nothing to decode), so the attribute's string is the
// octets between the quotes. The value node is built as the reader builds it
// (an element of string attributes and element children) and its canonical
// text is written beside it by the renderer's own rule for a string
// attribute (code/render.v needs_quoted_attr): bare when it is a
// name-start-led run of ident parts that does not auto-type, else
// cx.cx_choose_quote_render's image. fabric_emit_scan_test.v holds the scan to
// the general path over a corpus: the same value (its ast-bin octets), the
// same event frame, the same reply.

// fs_scan_plain_byte — a byte the scan takes inside a quoted attribute value
fn fs_scan_plain_byte(b u8) bool {
	if b < 0x20 || b > 0x7e {
		return false
	}
	return b !in [`"`, `'`, `\\`, `$`, `{`, `}`, `[`, `]`, `<`, `>`, `&`, `:`, `@`]
}

// fs_scan_tbl — what the scan asks of an octet inside a quoted value, one
// look an octet: bit 0 it is plain (fs_scan_plain_byte), bit 1 it is an
// ident part (cx.is_ident_part) — a value all of ident parts that begins
// with a name start is written bare unless it auto-types
const fs_scan_tbl = fs_scan_table()

fn fs_scan_table() []u8 {
	mut t := []u8{len: 256}
	for k in 0 .. 256 {
		if fs_scan_plain_byte(u8(k)) {
			t[k] |= 1
		}
		if cx.is_ident_part(u8(k)) {
			t[k] |= 2
		}
	}
	return t
}

// fs_scan_depth / fs_scan_attrs — the nesting and the attributes of one
// element the scan takes; more is the general path's
const fs_scan_depth = 8
const fs_scan_attrs = 32

// fs_scan_ident_ask — an ident-shaped value this long or shorter is asked of
// cx.cx_would_autotype; a longer one that begins with a letter is not asked:
// every typed scalar image begins with a digit, a sign, `.` or `:`, or is a
// keyword of a few letters (true / false / null / the float keywords), and
// the ask walks a 1 KB string several times (~2.6 us, box-p p8)
const fs_scan_ident_ask = 16

// FsNames — the names a reader's scans have seen (a channel, an element's
// name, an attribute's name): the same few every emit of a stream, each a
// string made once, not once an emit. It keeps the first fs_names_keep.
const fs_names_keep = 8

struct FsNames {
mut:
	v [fs_names_keep]string
	n int
}

// of — the string of the `len` octets at `p`: the one kept, or a new one
// (kept while there is room)
fn (mut c FsNames) of(p &u8, len int) string {
	for k in 0 .. c.n {
		if c.v[k].len == len && unsafe { C.memcmp(c.v[k].str, p, len) } == 0 {
			return c.v[k]
		}
	}
	s := unsafe { tos(p, len) }.clone()
	if c.n < fs_names_keep {
		c.v[c.n] = s
		c.n++
	}
	return s
}

struct FsScan {
mut:
	p &u8 = unsafe { nil }
	n int
	i int
	// the event frame as it is written: `o` its buffer of `cap` octets, `w`
	// the octets written. The image is never longer than the request (a
	// quoted value's image is itself between two quotes or bare, and
	// `[channel-value channel=` stands for `[emit channel=` and ` [value `),
	// so the buffer — the request's length and 48 — holds it; a write that
	// would pass its end sets `over` and the scan answers nothing
	o    &u8 = unsafe { nil }
	w    int
	cap  int
	over bool
	// the last qstr was all ident parts (fs_scan_tbl bit 1)
	q_ident bool
	q_at    int
	names   &FsNames = unsafe { nil }
}

@[inline]
fn (mut s FsScan) put(b u8) {
	if s.w >= s.cap {
		s.over = true
		return
	}
	unsafe {
		s.o[s.w] = b
	}
	s.w++
}

@[inline]
fn (mut s FsScan) puts(p &u8, len int) {
	if s.w + len > s.cap {
		s.over = true
		return
	}
	unsafe { vmemcpy(s.o + s.w, p, len) }
	s.w += len
}

@[inline]
fn (s &FsScan) at(k int) u8 {
	return unsafe { s.p[k] }
}

fn (mut s FsScan) lit(l string) bool {
	if s.i + l.len > s.n {
		return false
	}
	if unsafe { C.memcmp(s.p + s.i, l.str, l.len) } != 0 {
		return false
	}
	s.i += l.len
	return true
}

// name — [a-z][a-z0-9-]* at the cursor
fn (mut s FsScan) name() ?string {
	b0 := s.i
	if b0 >= s.n || s.at(b0) < `a` || s.at(b0) > `z` {
		return none
	}
	mut k := b0 + 1
	for k < s.n {
		b := s.at(k)
		if (b >= `a` && b <= `z`) || (b >= `0` && b <= `9`) || b == `-` {
			k++
			continue
		}
		break
	}
	s.i = k
	return s.names.of(unsafe { s.p + b0 }, k - b0)
}

// qspan — a quoted run of plain bytes at the cursor: its length, the run at
// s.p + s.q_at. s.q_ident: every octet of it is an ident part.
fn (mut s FsScan) qspan() ?int {
	if s.i >= s.n {
		return none
	}
	q := s.at(s.i)
	if q != `"` && q != `'` {
		return none
	}
	b0 := s.i + 1
	t := unsafe { &u8(fs_scan_tbl.data) }
	mut all := u8(3)
	mut k := b0
	for k < s.n {
		b := s.at(k)
		if b == q {
			break
		}
		f := unsafe { t[b] }
		if f & 1 == 0 {
			return none
		}
		all &= f
		k++
	}
	if k >= s.n {
		return none
	}
	s.i = k + 1
	s.q_ident = all & 2 != 0
	s.q_at = b0
	return k - b0
}

// qstr — a quoted run of plain bytes at the cursor; the string between the
// quotes (qspan)
fn (mut s FsScan) qstr() ?string {
	len := s.qspan()?
	return unsafe { tos(s.p + s.q_at, len) }.clone()
}

// image writes a string attribute value's canonical image: the renderer's
// rule for it (code/render.v render_attr_value_to). `v` is a run of plain
// octets (qstr), `ident_parts` whether all of them are ident parts. A value
// that is not written bare is quoted as cx.cx_choose_quote quotes it: a
// plain run holds no quote, no backslash and no control octet, so its image
// is the run between two `'` — nothing to choose and nothing to escape.
fn (mut s FsScan) image(v string, ident_parts bool) {
	if ident_parts && v.len > 0 && cx.is_name_start(v[0]) {
		letter := v[0] != `_`
		if (v.len > fs_scan_ident_ask && letter) || !cx.cx_would_autotype(v.clone()) {
			s.puts(v.str, v.len)
			return
		}
	}
	s.put(`'`)
	s.puts(v.str, v.len)
	s.put(`'`)
}

// elem — E at the cursor: its canonical text written to the frame, its name
// answered. No node is made of it (cx-platform-fabric#11: the value's text
// in the event frame is the value; fab_value_of_text reads it back).
fn (mut s FsScan) elem(depth int) ?string {
	if depth > fs_scan_depth || s.i >= s.n || s.at(s.i) != `[` {
		return none
	}
	s.i++
	name := s.name()?
	if (name.len == 3 && (name == 'ref' || name == 'err'))
		|| (name.len == 4 && (name == 'true' || name == 'null')) || (name.len == 5 && name == 'false') {
		return none // heads the reader reads its own way
	}
	s.put(`[`)
	s.puts(name.str, name.len)
	mut seen := [fs_scan_attrs]string{}
	mut na := 0
	mut items := 0
	for {
		if s.i >= s.n {
			return none
		}
		b := s.at(s.i)
		if b == `]` {
			s.i++
			break
		}
		if b != ` ` {
			return none
		}
		s.i++
		if s.i < s.n && s.at(s.i) == `[` {
			s.put(` `)
			s.elem(depth + 1)?
			items++
			continue
		}
		if items > 0 || na >= fs_scan_attrs {
			return none
		}
		an := s.name()?
		if s.i >= s.n || s.at(s.i) != `=` {
			return none
		}
		s.i++
		for k in 0 .. na {
			if seen[k] == an {
				return none
			}
		}
		vlen := s.qspan()?
		// the run where it stands in the request: read, never kept
		v := unsafe { tos(s.p + s.q_at, vlen) }
		s.put(` `)
		s.puts(an.str, an.len)
		s.put(`=`)
		s.image(v, s.q_ident)
		seen[na] = an
		na++
	}
	s.put(`]`)
	return name
}

// fs_pre_scan_emit — the FsPre of a request frame that is an emit of the
// scan's shape (scanned: its channel, value, event frame at no drops on
// stream 0 and null reply), read from the frame's octets `raw`; an FsPre{}
// for any other frame. `null_text` is render_canonical(bus_null()).
fn fs_pre_scan_emit(raw []u8, null_text string) FsPre {
	mut names := FsNames{}
	return fs_pre_scan_emit_in(raw, null_text, mut names)
}

// fs_pre_scan_emit_in — fs_pre_scan_emit keeping the names it reads in
// `names` (its reader's: the channel, the elements' and attributes' names of
// a stream are the same few every emit)
fn fs_pre_scan_emit_in(raw []u8, null_text string, mut names FsNames) FsPre {
	// xsp.md §2: version, type, stream (8), flags, principal length (2),
	// the principal, payload length (4), the payload. A text request with no
	// frame principal and no flag, and nothing after its payload.
	if raw.len < 17 + 30 || raw[0] != code.xsp_version || raw[1] != 1 || raw[10] != 0 || raw[11] != 0
		|| raw[12] != 0 {
		return FsPre{}
	}
	paylen := (i64(raw[13]) << 24) | (i64(raw[14]) << 16) | (i64(raw[15]) << 8) | i64(raw[16])
	if paylen != i64(raw.len - 17) {
		return FsPre{}
	}
	if raw[2] & 0x80 != 0 || null_text.len > 255 {
		return FsPre{} // a stream id above 2^63 - 1
	}
	// the event frame, built once: its payload is written behind the 17
	// octets of its header, filled in when its length is known
	mut ev := []u8{len: raw.len + 48}
	mut s := FsScan{
		p:     unsafe { &u8(raw.data) + 17 }
		n:     raw.len - 17
		o:     unsafe { &u8(ev.data) }
		w:     17
		cap:   ev.len
		names: unsafe { &names }
	}
	if !s.lit('[emit channel=') {
		return FsPre{}
	}
	llen := s.qspan() or { return FsPre{} }
	if llen == 0 || !s.lit(' [value ') {
		return FsPre{}
	}
	label := names.of(unsafe { s.p + s.q_at }, llen)
	cv := '[channel-value channel='
	s.puts(cv.str, cv.len)
	s.image(label, s.q_ident)
	s.put(` `)
	val_at := s.w
	head := s.elem(1) or { return FsPre{} }
	val_len := s.w - val_at
	if !s.lit(']]') || s.i != s.n {
		return FsPre{}
	}
	s.put(`]`)
	if s.over {
		return FsPre{}
	}
	mut stream := u64(0)
	for k in 2 .. 10 {
		stream = (stream << 8) | u64(raw[k])
	}
	// xsp.md §2, what xsp_frame_octets(2, 0, '', false, false, payload) writes:
	// version, type event, stream 0, no flag, no principal, the payload length
	evlen := u32(s.w - 17)
	unsafe {
		s.o[0] = code.xsp_version
		s.o[1] = 2
		s.o[13] = u8(evlen >> 24)
		s.o[14] = u8(evlen >> 16)
		s.o[15] = u8(evlen >> 8)
		s.o[16] = u8(evlen)
	}
	ev.trim(s.w)
	// the null reply on the request's stream, one array
	mut reply := []u8{len: 17 + null_text.len}
	unsafe {
		mut r := &u8(reply.data)
		r[0] = code.xsp_version
		r[1] = 3
		vmemcpy(r + 2, &u8(raw.data) + 2, 8)
		r[16] = u8(null_text.len)
		vmemcpy(r + 17, null_text.str, null_text.len)
	}
	return FsPre{
		scanned:  true
		stream:   i64(stream)
		val_at:   val_at
		val_len:  val_len
		val_head: head
		ev_label: label
		ev_frame: ev
		reply:    reply
	}
}

// fs_emit_value — an emit's value: the first item of its last [value …] child
fn fs_emit_value(req cx.Element) ?cx.Node {
	for i := req.items.len - 1; i >= 0; i-- {
		it := req.items[i]
		if it.is_element() && it.element().name == 'value' && it.element().items.len > 0 {
			return it.element().items[0]
		}
	}
	return none
}

// fs_dispatch_pre_locked — fs_dispatch_locked with the request as the reader
// parsed it (pre.done), or parsing it here (an FsPre{})
// fs_pong_bytes — xsp.md §5.1: the pong echoes the ping's stream-id and payload
// VERBATIM (opaque echo; binary stays binary). The payload used to be dropped —
// the divergence the stream-4 ledger recorded at W3; fixed at W6 for the parity
// posture (the store-profile listener has echoed from birth).
fn fs_pong_bytes(fe cx.Element, stream i64) ?[]u8 {
	if pv := xsp_payload_value(fe) {
		if el_attr_str(fe, 'binary') == 'true' {
			return xsp_bin_frame_bytes('pong', stream, pv)
		}
		txt := arg_string(pv) or { '' }
		return store.sx_frame_text('pong', stream, txt, false)
	}
	return store.sx_frame_text('pong', stream, '', false)
}

// fs_pong_offlock — cx-platform-fabric#25: the reader answers a ping without
// srv.mu: the pong goes on the connection's outbound queue under oq_mu alone
// (never on the socket from here — fs_send_inline's order rests on srv.mu), the
// parked writer is woken, and the connection is stamped as heard (last_seen,
// which the liveness sweeper reads under srv.mu). false: the locked turn
// answers it — a queue at the wedged bound (that turn closes the connection),
// a queue whose writer ended, or a pong that did not render.
fn fs_pong_offlock(mut c FsConn, fe cx.Element) bool {
	b := fs_pong_bytes(fe, el_attr_str(fe, 'stream').i64()) or { return false }
	c.oq_mu.lock()
	if c.oq_closed || c.oq_gone
		|| c.oq_bytes + c.oq_flight_bytes + b.len > fs_out_cap_bytes {
		c.oq_mu.unlock()
		return false
	}
	c.oq << b
	c.oq_sid << -1
	c.oq_bytes += b.len
	wake := c.oq_idle
	c.oq_idle = false
	if wake {
		c.oq_wakes++
	}
	c.oq_mu.unlock()
	if wake {
		c.oq_sem.post()
	}
	stdatomic.store_i64(&c.last_seen, fs_now_ms())
	return true
}

fn fs_dispatch_pre_locked(mut srv FabricServer, mut c FsConn, fe cx.Element, pre FsPre) {
	ftype := el_attr_str(fe, 'type')
	stream := el_attr_str(fe, 'stream').i64()
	if ftype == 'ping' {
		b := fs_pong_bytes(fe, stream) or { return }
		fs_send_locked(mut srv, c.id, b)
		return
	}
	if ftype == 'credit' {
		// xsp.md §5.2 (#560): grants N credits on the subscription whose id
		// is the frame's stream. Negotiated-only on the wire (the client saw
		// `credit` in [fabric-session]); meaningful for windowed observe
		// subs — a group sub's window replenishes through cumulative ack.
		if !c.established {
			fs_error_bin_locked(mut srv, c.id, stream, mk_err(fab_err_attach,
				'E_FABRIC_ATTACH: credit before attach'))
			return
		}
		n := xsp_payload_value(fe) or { bus_int(0) }
		// a data-bin scalar payload decodes wrapped (`[_ 1]`) — unwrap it.
		inner := if n.is_element() && n.element().items.len > 0 { n.element().items[0] } else { n }
		mut grant := i64(0)
		if inner.is_scalar_node() {
			v := inner.scalar_node().value
			if v.is_int() {
				grant = v.int_value()
			}
		}
		if grant < 1 {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
				'E_FABRIC_WIRE: credit frame payload must be an integer ≥ 1'))
			return
		}
		mut s := srv.subs[int(stream)] or {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
				'E_FABRIC_WIRE: credit on unknown subscription ${stream}'))
			return
		}
		if s.conn_id != c.id {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
				'E_FABRIC_WIRE: credit on a subscription this connection does not hold'))
			return
		}
		fs_credit_locked(mut srv, int(stream), grant)
		return
	}
	if ftype == 'reply' || ftype == 'error' {
		// §12.1: a responder answering a pushed request frame — the only
		// reply/error a client legitimately sends. The §4.8 demotion rule
		// holds here exactly as on verb frames.
		if !c.established {
			fs_error_bin_locked(mut srv, c.id, stream, mk_err(fab_err_attach,
				'E_FABRIC_ATTACH: reply before attach'))
			return
		}
		rfp := el_attr_str(fe, 'principal')
		if rfp != '' && rfp != c.principal {
			fs_error_locked(mut srv, c.id, stream, mk_err('cx-err:CXER-XSP-AUTH-PRINCIPAL-MISMATCH',
				'E_FABRIC: frame principal "${rfp}" ≠ session principal "${c.principal}" (§4.8)'))
			return
		}
		fs_route_rr_answer_locked(mut srv, mut c, stream, fe, ftype == 'error')
		return
	}
	if ftype != 'request' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: clients send request/reply/ping frames (got ${ftype})'))
		return
	}
	payload := xsp_payload_value(fe) or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: request frame has no payload'))
		return
	}
	if !c.established {
		fs_attach_locked(mut srv, mut c, stream, payload)
		return
	}
	// §4.8 demotion rule on the live channel: a non-empty frame principal must
	// equal the session principal byte-for-byte; empty inherits it.
	fp := el_attr_str(fe, 'principal')
	if fp != '' && fp != c.principal {
		fs_error_locked(mut srv, c.id, stream, mk_err('cx-err:CXER-XSP-AUTH-PRINCIPAL-MISMATCH',
			'E_FABRIC: frame principal "${fp}" ≠ session principal "${c.principal}" (§4.8)'))
		return
	}
	// verbs ride TEXT frames (canonical CX; see xsp_text_frame_bytes): a data-bin
	// verb payload would silently canonicalize the published event's element
	// tree, so it refuses loudly instead.
	if el_attr_str(fe, 'binary') == 'true' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: fabric verbs ride text frames carrying canonical CX (binary=false); a data-bin payload would rewrite the event tree (element-as-map canonicalization)'))
		return
	}
	text := arg_string(payload) or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: text request payload must be a string of canonical CX'))
		return
	}
	if pre.done && !pre.ok {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: unparseable request payload: ${pre.err}'))
		return
	}
	parsed := if pre.done {
		*pre.doc
	} else {
		cx.parse(text) or {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
				'E_FABRIC_WIRE: unparseable request payload: ${err.msg()}'))
			return
		}
	}
	if parsed.elements.len == 0 || !parsed.elements[0].is_element() {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: request payload must be one verb element'))
		return
	}
	req := parsed.elements[0].element()
	if store.fab_trace_on() {
		// name the sequencer HOLDER: one line per verb turn ≥ 1ms, so a
		// dispatch-wait line's culprit is the turn that printed just before it.
		t_turn := time.sys_mono_now()
		srv.pre = pre
		fs_dispatch_verb_locked(mut srv, mut c, stream, req)
		srv.pre = FsPre{}
		turn_us := (time.sys_mono_now() - t_turn) / 1000
		if turn_us >= 1000 {
			eprintln('[fab-trace side=daemon step=turn verb=${req.name} conn=${c.id} us=${turn_us} wall-us=${fab_trace_wall_us()}]')
		}
		return
	}
	srv.pre = pre
	fs_dispatch_verb_locked(mut srv, mut c, stream, req)
	srv.pre = FsPre{}
}

// fs_dispatch_verb_locked routes one established-channel verb element —
// split from fs_dispatch_locked so the #617 trace can time a turn without
// duplicating the match.
fn fs_dispatch_verb_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	match req.name {
		'publish' {
			fs_publish_locked(mut srv, mut c, stream, req)
		}
		'publish-batch' {
			fs_publish_batch_locked(mut srv, mut c, stream, req)
		}
		'declare' {
			fs_declare_locked(mut srv, mut c, stream, req)
		}
		'declared' {
			fs_declared_locked(mut srv, mut c, stream, req)
		}
		'subscribe' {
			if req.attr('channel') != '' {
				fs_subscribe_transient_locked(mut srv, mut c, stream, req)
			} else {
				fs_subscribe_durable_locked(mut srv, mut c, stream, req, false)
			}
		}
		'observe' {
			fs_subscribe_durable_locked(mut srv, mut c, stream, req, true)
		}
		'ack' {
			fs_ack_locked(mut srv, mut c, stream, req)
		}
		'poll' {
			fs_poll_locked(mut srv, mut c, stream, req)
		}
		'unsubscribe' {
			fs_unsubscribe_locked(mut srv, mut c, stream, req)
		}
		'emit' {
			fs_emit_locked(mut srv, mut c, stream, req)
		}
		'read' {
			fs_read_channel_locked(mut srv, mut c, stream, req)
		}
		'respond' {
			fs_respond_locked(mut srv, mut c, stream, req)
		}
		'request' {
			fs_request_locked(mut srv, mut c, stream, req)
		}
		'session' {
			// xsp.md §5.0 surface 2 (stream 4, §4.4a): semantic tokens are
			// negotiated INSIDE the signed transcript (M1/M2 offers, M4
			// confirmed); this post-attach query only tunes operational
			// limits and RESTATES the confirmed set — it never extends it.
			// `heartbeat` is operational (liveness cadence), listed always.
			mut feats := 'heartbeat'
			if c.confirmed_features != '' {
				feats += ' ' + c.confirmed_features
			}
			fs_reply_locked(mut srv, c.id, stream, cx.mk_element(cx.Element{
				name:  'fabric-session'
				attrs: [
					bus_attr('features', feats),
					bus_attr_int('liveness-ms', int(srv.cfg.liveness_ms)),
					bus_attr_int('pending-window', srv.cfg.pending_window),
					// RULED: FRAME-1: the frame bound this daemon reads within
					bus_attr_int('max-frame-bytes', srv.cfg.max_frame_bytes),
					bus_attr_int('request-timeout-ms', int(srv.cfg.request_timeout_ms)),
				]
			}))
			if c.otr.len > 0 && store.fab_trace_on() {
				c.otr << time.sys_mono_now() // session reply queued
				fs_open_trace_line(c)
			}
		}
		'rotate' {
			fs_rotate_request_locked(mut srv, mut c, stream, req)
		}
		else {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
				'E_FABRIC_WIRE: unknown verb [${req.name}] (publish|subscribe|observe|ack|unsubscribe|emit|read|respond|request|session|rotate)'))
		}
	}
}

// ── attach (XSP-AUTH responder, stream 0) ─────────────────────────────────

// fs_open_stamp — one step of an open's daemon stamps (cx-platform-fabric#33
// slice D; CX_FABRIC_TRACE=1 only, and only while the open is traced)
fn fs_open_stamp(mut c FsConn) {
	if c.otr.len > 0 && c.otr.len < 11 && store.fab_trace_on() {
		c.otr << time.sys_mono_now()
	}
}

// fs_open_trace_line prints the daemon's stamps of one open, on the
// monotonic clock the client's open line also prints (absolute ns)
fn fs_open_trace_line(c &FsConn) {
	names := ['acc', 'rd0', 'm1in', 'eph', 'm2', 'm2q', 'm3in', 'm4', 'm4q', 'sin', 'sq']
	mut parts := []string{}
	for i, v in c.otr {
		n := if i < names.len { names[i] } else { 'x${i}' }
		parts << '${n}=${v}'
	}
	ws := c.otw.map(it.str()).join(',')
	eprintln('[fab-trace side=daemon step=open conn=${c.id} ${parts.join(' ')} writes=${ws}]')
}

fn fs_attach_locked(mut srv FabricServer, mut c FsConn, stream i64, payload cx.Node) {
	if !payload.is_element() {
		fs_error_bin_locked(mut srv, c.id, stream, mk_err(fab_err_attach,
			'E_FABRIC_ATTACH: attach expects [xsp-auth …] payloads before any verb'))
		return
	}
	msg := payload.element()
	phase := el_attr_str(msg, 'phase')
	match phase {
		'hello' {
			// M1 → M2: fresh responder nonce/ephemeral per handshake, signed
			// challenge via the shipped calculus.
			nonce := crypto_random_octets(32) or {
				fs_error_bin_locked(mut srv, c.id, stream, mk_err(fab_err_attach,
					'E_FABRIC_ATTACH: entropy unavailable'))
				return
			}
			eph_priv := crypto_random_octets(32) or {
				fs_error_bin_locked(mut srv, c.id, stream, mk_err(fab_err_attach,
					'E_FABRIC_ATTACH: entropy unavailable'))
				return
			}
			mut sk := eph_priv.clone()
			x25519_clamp(mut sk)
			eph_pub := x25519_scalar_base_mult(sk)
			fs_open_stamp(mut c) // ephemeral key made
			opts := cx.mk_map([
				session_kv('did', crypto_string_node(srv.cfg.identity_did)),
				session_kv('nonce', bytes_node(nonce)),
				session_kv('eph', bytes_node(eph_pub)),
				session_kv('key', bytes_node(srv.cfg.identity_seed)),
				// §4.4a: the daemon's semantic token set, offered inside
				// the signed transcript (the advert only RESTATES the
				// confirmed intersection — it can never extend it).
				session_kv('offer-profiles', crypto_string_node('xap')),
				session_kv('offer-features', crypto_string_node('credit publish-batch resume rotate poll')),
			])
			m2 := xsp_auth_stdlib_builtin('xsp-auth-challenge', [cx.mk_element(msg), opts]) or {
				fs_error_bin_locked(mut srv, c.id, stream, mk_err(fab_err_attach,
					'E_FABRIC_ATTACH: challenge failed'))
				return
			}
			if is_err_value(m2) {
				fs_error_bin_locked(mut srv, c.id, stream, m2)
				return
			}
			c.has_pend = true
			c.pend_m1 = msg
			c.pend_m2 = m2.element()
			c.pend_eph_priv = eph_priv
			fs_open_stamp(mut c) // challenge signed
			fs_reply_bin_locked(mut srv, c.id, stream, m2)
			fs_open_stamp(mut c) // M2 queued
		}
		'prove' {
			// M3 → M4: [$session:attach-xsp] is the WHOLE §4 verification; the
			// M3 [attach [tenant …]] routes to the mount (structural partition).
			if !c.has_pend {
				fs_error_bin_locked(mut srv, c.id, stream, mk_err(fab_err_attach,
					'E_FABRIC_ATTACH: prove without a pending hello on this connection'))
				return
			}
			m1 := c.pend_m1
			m2 := c.pend_m2
			eph_priv := c.pend_eph_priv
			c.has_pend = false
			tenant := xsp_m3_tenant(msg)
			if tenant == '' {
				fs_error_bin_locked(mut srv, c.id, stream, mk_err(fab_err_tenant,
					'E_FABRIC_TENANT: M3 [attach] names no [tenant …]'))
				return
			}
			if tenant !in srv.mounts {
				fs_error_bin_locked(mut srv, c.id, stream, mk_err(fab_err_tenant,
					'E_FABRIC_TENANT: no fabric mounted for tenant "${tenant}"'))
				return
			}
			// the PROVEN principal: the authenticated initiator DID, or the
			// deployment's anonymous floor for an anonymous peer (§4.7)
			mut principal := xsp_auth_child_text(m1, 'initiator') or { '' }
			if principal == '' && !srv.cfg.mutual {
				principal = srv.cfg.floor
			}
			// M3 -> M4: the xsp-auth calculus's confirm is the WHOLE §4
			// verification (transcript, channel binding, key confirmation,
			// the §4.4a offer intersection, require-mutual), and nothing else.
			// cx-platform-store#160 / fabric#22: this turn ran the session
			// layer's attach-xsp, which also ESTABLISHED a session — a record
			// and its index aliases in the identity layer's process-wide
			// mem:// session store — on every handshake. Nothing on the served
			// path reads it back (the connection holds its principal and
			// tenant) and nothing detached it, so a long-lived daemon kept
			// ~4.4 KB per connection it ever served. The store daemon's attach
			// dropped the same detour (RULED: RS-6, sx_attach_confirm). M4's
			// [session …] is the connection's own label, outside the signed
			// transcript: nothing is stored under it.
			mut confirm_opts := [
				session_kv('eph-priv', bytes_node(eph_priv)),
			]
			if srv.cfg.mutual {
				confirm_opts << session_kv('require-mutual', crypto_string_node('true'))
			}
			if principal != '' {
				confirm_opts << session_kv('session', cx.mk_element(cx.Element{
					name:  'session'
					attrs: [mk_attr('id', 'fabric:${tenant}:${c.id}')]
					items: [
						cx.mk_element(cx.Element{
							name:  'principal'
							items: [crypto_string_node(principal)]
						}),
						cx.mk_element(cx.Element{
							name:  'tenant'
							items: [crypto_string_node(tenant)]
						}),
					]
				}))
			}
			m4 := xsp_auth_stdlib_builtin('xsp-auth-confirm', [cx.mk_element(m1),
				cx.mk_element(m2), cx.mk_element(msg), cx.mk_map(confirm_opts)]) or {
				fs_error_bin_locked(mut srv, c.id, stream, mk_err(fab_err_attach,
					'E_FABRIC_ATTACH: the xsp-auth confirm verb did not dispatch'))
				return
			}
			if is_err_value(m4) {
				// the exact CXER-XSP-AUTH-* refusal, verbatim — fail-closed.
				fs_error_bin_locked(mut srv, c.id, stream, m4)
				return
			}
			if principal == '' {
				// an anonymous peer with no anonymous floor (§4.7) — the
				// session layer's refusal, kept
				fs_error_bin_locked(mut srv, c.id, stream, mk_err('cx-err:CXER4803',
					'E_SESSION_NO_PRINCIPAL: anonymous peer and no `anonymous-floor` principal in cfg (§4.7)'))
				return
			}
			c.established = true
			c.principal = principal
			c.tenant = tenant
			// hold the transcript-confirmed feature set for the §5.0 surface-2
			// advert (restated there, never extended).
			if m4.is_element() {
				c.confirmed_features = xsp_auth_child_text(m4.element(), 'confirmed-features') or { '' }
			}
			c.handle.read_deadline_ms = store.xsp_idle_tick_ms // M4 exchanged (RULED: 1317-h)
			fs_open_stamp(mut c) // confirm verified
			fs_reply_bin_locked(mut srv, c.id, stream, m4)
			fs_open_stamp(mut c) // M4 queued
		}
		else {
			fs_error_bin_locked(mut srv, c.id, stream, mk_err(fab_err_attach,
				'E_FABRIC_ATTACH: expects phase=hello or phase=prove (got "${phase}")'))
		}
	}
}

// ── verbs ─────────────────────────────────────────────────────────────────

// fs_publish_locked sequences one durable publish: grant check, then the
// EMBEDDED fabric_publish (journal append under the per-stream commit lock —
// the sequencing, §10) with the attribution actor FORCED to the session
// principal (§11: claimed fields never bind), then delivery pumps for every
// live subscription on the stream.
fn fs_publish_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	sname := req.attr('stream')
	if sname == '' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: publish needs stream='))
		return
	}
	if !fs_granted(&srv.cfg, c.principal, 'publish', sname) {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: "${c.principal}" holds no publish grant on stream "${sname}"'))
		return
	}
	if mnt := srv.mounts[c.tenant] {
		if mnt.rotating {
			// #640: an append that lands mid-copy would vanish from the hot
			// window on the swap — refuse loudly; the client retries after
			// the rotation's [rotated] completes.
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_rotating,
				'E_FABRIC_ROTATING: mount "${mnt.name}" is rotating its journal — retry the publish shortly'))
			return
		}
	}
	mut event := bus_null()
	mut has_event := false
	mut extra := []cx.MapEntry{}
	for it in req.items {
		if it.is_element() {
			if it.element().name == 'event' && it.element().items.len > 0 {
				event = it.element().items[0]
				has_event = true
			} else if it.element().name == 'attribution' {
				// The served attribution vocabulary is CLOSED: actor/authority
				// are server-owned (the session principal commits, §11), and
				// journal ignores keys outside its own vocabulary — so
				// anything the server would drop or override refuses LOUDLY
				// instead of silently vanishing. A claimed actor equal to the
				// session principal is redundant-but-fine; a different one is
				// the §4.8 principal-mismatch refusal, exactly as the xap
				// host demotes claimed author=. Only expect-pos — the
				// caller-legitimate optimistic-concurrency key — forwards.
				for kv in it.element().items {
					if !kv.is_element() {
						continue
					}
					kve := kv.element()
					match kve.name {
						'actor' {
							mut claimed := ''
							if kve.items.len > 0 {
								claimed = arg_string(kve.items[0]) or { '' }
							}
							if claimed != c.principal {
								fs_error_locked(mut srv, c.id, stream, mk_err('cx-err:CXER-XSP-AUTH-PRINCIPAL-MISMATCH',
									'E_FABRIC: claimed attribution actor "${claimed}" ≠ session principal "${c.principal}" (§4.8 — the session principal commits)'))
								return
							}
						}
						'expect-pos' {
							// the wire frame carries attribution as an
							// element child; forward it as a map entry.
							pv := if kve.items.len > 0 { kve.items[0] } else { cx.mk_null() }
							extra << cx.mk_entry(kve.name, pv)
						}
						else {
							fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
								'E_FABRIC_WIRE: attribution key "${kve.name}" is not client-settable on the served tier (actor/authority are the session\'s; journal ignores unknown keys — put metadata in the event)'))
							return
						}
					}
				}
			}
		}
	}
	if !has_event {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: publish needs an [event …] child'))
		return
	}
	mount := srv.mounts[c.tenant] or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_tenant,
			'E_FABRIC_TENANT: no fabric mounted for tenant "${c.tenant}"'))
		return
	}
	mut entries := [
		session_kv('actor', bus_str(c.principal)),
		session_kv('authority', bus_str('fabric:publish')),
	]
	entries << extra
	attribution := cx.mk_map(entries)
	r := fabric_publish([mount.fab_elem, bus_str(sname), event, attribution])
	if is_err_value(r) {
		fs_error_locked(mut srv, c.id, stream, r)
		return
	}
	fs_reply_locked(mut srv, c.id, stream, r)
	// delivery: pump every live durable subscription on this (tenant, stream).
	mut targets := []int{}
	for sid, s in srv.subs {
		if s.active && s.channel == '' && s.tenant == c.tenant && s.stream == sname {
			targets << sid
		}
	}
	for sid in targets {
		fs_pump_request_locked(mut srv, sid)
	}
}

// fs_publish_batch_locked appends N events to one stream in ONE verb turn
// (#607): [publish-batch stream=… [event …]+ [attribution …]?] →
// [receipt-batch stream=… first=F last=L count=N]. Validation is ATOMIC —
// every event shape, the grant, and the attribution vocabulary are checked
// BEFORE the first append, so a refusal appends nothing. An append-time
// FAULT mid-batch (a store failure — the journal is append-only, landed
// entries cannot be unwound) replies an [err … landed=k first=F] so the
// client folds exactly what the stream holds. Delivery pumps once for the
// whole batch. Attribution rules are fs_publish_locked's, applied once for
// the batch (the session principal commits, §11/§4.8).
fn fs_publish_batch_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	tr := store.fab_trace_on()
	t_entry := time.sys_mono_now()
	entry_wall := if tr { fab_trace_wall_us() } else { i64(0) }
	sname := req.attr('stream')
	if sname == '' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: publish-batch needs stream='))
		return
	}
	if !fs_granted(&srv.cfg, c.principal, 'publish', sname) {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: "${c.principal}" holds no publish grant on stream "${sname}"'))
		return
	}
	if mnt := srv.mounts[c.tenant] {
		if mnt.rotating {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_rotating,
				'E_FABRIC_ROTATING: mount "${mnt.name}" is rotating its journal — retry the batch shortly'))
			return
		}
	}
	mut events := []cx.Node{}
	for it in req.items {
		if it.is_element() {
			if it.element().name == 'event' {
				if it.element().items.len == 0 {
					fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire, 'E_FABRIC_WIRE: publish-batch event ${
						events.len + 1} is empty — a refused batch appends NOTHING (atomic validation)'))
					return
				}
				events << it.element().items[0]
			} else if it.element().name == 'attribution' {
				for kv in it.element().items {
					if !kv.is_element() {
						continue
					}
					kve := kv.element()
					match kve.name {
						'actor' {
							mut claimed := ''
							if kve.items.len > 0 {
								claimed = arg_string(kve.items[0]) or { '' }
							}
							if claimed != c.principal {
								fs_error_locked(mut srv, c.id, stream, mk_err('cx-err:CXER-XSP-AUTH-PRINCIPAL-MISMATCH',
									'E_FABRIC: claimed attribution actor "${claimed}" ≠ session principal "${c.principal}" (§4.8 — the session principal commits)'))
								return
							}
						}
						'expect-pos' {
							// optimistic concurrency is a SINGLE-append
							// contract — a batch has no one position to expect.
							fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
								'E_FABRIC_WIRE: expect-pos does not compose with publish-batch (single-append optimistic concurrency) — use publish'))
							return
						}
						else {
							fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
								'E_FABRIC_WIRE: attribution key "${kve.name}" is not client-settable on the served tier (actor/authority are the session\'s; journal ignores unknown keys — put metadata in the event)'))
							return
						}
					}
				}
			}
		}
	}
	if events.len == 0 {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: publish-batch needs at least one [event …] child'))
		return
	}
	mount := srv.mounts[c.tenant] or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_tenant,
			'E_FABRIC_TENANT: no fabric mounted for tenant "${c.tenant}"'))
		return
	}
	// §9.3: a declared stream's schema check is part of the batch's atomic validation
	mf, _, mok := fab_get_open(mount.fab_elem)
	if mok {
		for ev in events {
			if e := fab_publish_schema_check(mf, sname, ev) {
				fs_error_locked(mut srv, c.id, stream, e)
				return
			}
		}
	}
	attribution := cx.mk_map([
		session_kv('actor', bus_str(c.principal)),
		session_kv('authority', bus_str('fabric:publish')),
	])
	// #614 group commit: the whole batch appends inside ONE store flush
	// scope — one segment pack + one manifest append instead of one per
	// event. Nothing is acknowledged until the release lands, so the
	// durability contract moves to the batch boundary.
	t_validated := time.sys_mono_now()
	store.jrn_flush_hold(mount.journal_elem)
	mut first := i64(0)
	mut last := i64(0)
	mut landed := 0
	mut fault := cx.Element{}
	mut has_fault := false
	for i, ev in events {
		r := fabric_publish([mount.fab_elem, bus_str(sname), ev, attribution])
		if is_err_value(r) {
			if r.is_element() {
				fault = *r.element()
			}
			has_fault = true
			break
		}
		mut seq := i64(0)
		if r.is_element() {
			seq = r.element().attr('seq').i64()
		}
		if i == 0 {
			first = seq
		}
		last = seq
		landed++
	}
	t_appended := time.sys_mono_now()
	mut rel_failed := false
	store.jrn_flush_release(mount.journal_elem) or { rel_failed = true }
	t_flushed := time.sys_mono_now()
	if rel_failed {
		// nothing durable — reply landed=0. The staged in-memory state
		// self-heals at the next successful flush (the store contract); a
		// client retry may then produce duplicates, which the group's
		// at-least-once redelivery contract already tolerates.
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: publish-batch flush failed — nothing durable (landed=0); retry the batch'))
		return
	}
	if has_fault {
		// append fault after `landed` durable entries: name exactly what
		// the stream now holds so the client folds the truth.
		mut fattrs := fault.attrs.clone()
		fattrs << bus_attr_int('landed', landed)
		if landed > 0 {
			fattrs << bus_attr_int('first', first)
		}
		fs_error_locked(mut srv, c.id, stream, cx.mk_element(cx.Element{
			name:  fault.name
			attrs: fattrs
			items: fault.items
		}))
		if landed > 0 {
			fs_batch_pump_locked(mut srv, c.tenant, sname)
		}
		return
	}
	fs_reply_locked(mut srv, c.id, stream, cx.mk_element(cx.Element{
		name:  'receipt-batch'
		attrs: [
			bus_attr('stream', sname),
			bus_attr_int('first', first),
			bus_attr_int('last', last),
			bus_attr_int('count', events.len),
		]
	}))
	t_replied := time.sys_mono_now()
	reply_wall := if tr { fab_trace_wall_us() } else { i64(0) }
	// delivery: ONE pump pass for the whole batch (not per event).
	fs_batch_pump_locked(mut srv, c.tenant, sname)
	if tr {
		t_done := time.sys_mono_now()
		eprintln('[fab-trace side=daemon verb=publish-batch conn=${c.id} stream=${sname} count=${events.len} entry-wall-us=${entry_wall} reply-wall-us=${reply_wall} validate-us=${(t_validated - t_entry) / 1000} append-us=${(t_appended - t_validated) / 1000} flush-us=${(t_flushed - t_appended) / 1000} reply-enq-us=${(t_replied - t_flushed) / 1000} pump-us=${(t_done - t_replied) / 1000} total-us=${(t_done - t_entry) / 1000}]')
	}
}

// fs_batch_pump_locked pumps every live durable subscription on
// (tenant, stream) once — the batch-amortized delivery pass.
fn fs_batch_pump_locked(mut srv FabricServer, tenant string, sname string) {
	mut targets := []int{}
	for sid, s in srv.subs {
		if s.active && s.channel == '' && s.tenant == tenant && s.stream == sname {
			targets << sid
		}
	}
	for sid in targets {
		fs_pump_request_locked(mut srv, sid)
	}
}

// fs_subscribe_durable_locked registers a durable subscription (observe=true
// for the read-only wire-tap form). Grouped subscriptions need `consume`,
// everything else `observe` (§11). The reply carries assigned= for grouped
// subs — sticky exclusive, a standby stays registered and takes over on
// failover (§19.3).
fn fs_subscribe_durable_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element, observe bool) {
	sname := req.attr('stream')
	if sname == '' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: subscribe/observe needs stream='))
		return
	}
	group := req.attr('group')
	if observe && group != '' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_group,
			'E_FABRIC_GROUP: an observe subscription takes no group (observe is read-only; no offsets)'))
		return
	}
	action := if group != '' { 'consume' } else { 'observe' }
	if !fs_granted(&srv.cfg, c.principal, action, sname) {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: "${c.principal}" holds no ${action} grant on stream "${sname}"'))
		return
	}
	pat_node := fs_pattern_child(req) or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: subscribe/observe needs a [pattern …] child (bus.md §2.2 data forms)'))
		return
	}
	pat, perr, pok := bus_compile_pattern(pat_node)
	if !pok {
		fs_error_locked(mut srv, c.id, stream, perr)
		return
	}
	mount := srv.mounts[c.tenant] or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_tenant,
			'E_FABRIC_TENANT: no fabric mounted for tenant "${c.tenant}"'))
		return
	}
	// §9.1 policy declaration: max-deliveries= and dlq= come together or not
	// at all; the policy is group state and needs a group; declaring a DLQ
	// destination requires a publish grant on it (a consume-only principal
	// cannot write into a stream through a policy side door).
	mut decl_max := i64(0)
	decl_dlq := req.attr('dlq')
	if req.has_attr('max-deliveries') {
		decl_max = req.attr('max-deliveries').i64()
	}
	if (decl_max != 0) != (decl_dlq != '') {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_policy,
			'E_FABRIC_POLICY: max-deliveries and dlq come together or not at all'))
		return
	}
	if decl_max < 0 || (req.has_attr('max-deliveries') && decl_max < 1) {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_policy,
			'E_FABRIC_POLICY: max-deliveries must be ≥ 1'))
		return
	}
	if decl_max > 0 {
		if group == '' {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_policy,
				'E_FABRIC_POLICY: a redelivery policy is group state (§9.1) — it needs a group subscription'))
			return
		}
		if !fs_granted(&srv.cfg, c.principal, 'publish', decl_dlq) {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
				'E_FABRIC_DENIED: "${c.principal}" holds no publish grant on dlq stream "${decl_dlq}" (declaring a policy writes there)'))
			return
		}
	}
	mut committed := i64(0)
	mut eff_max := i64(0)
	mut eff_dlq := ''
	if group != '' && mount.placed {
		// §10.1: the tenure stream is the group's offset store, and its
		// record carries the group's §9.1 policy and delivery count — a
		// declared policy is the group's unless the tenure is known to carry
		// another (refused), and a subscription declaring none inherits
		if decl_max > 0 && decl_dlq == sname {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_policy,
				'E_FABRIC_POLICY: dlq must differ from the source stream (no self-loop)'))
			return
		}
		eff_max = decl_max
		eff_dlq = decl_dlq
		mut t := srv.tenures[fs_assign_key(c.tenant, sname, group)] or { unsafe { nil } }
		if t != unsafe { nil } {
			t.mu.@lock()
			committed = t.offset
			rmax, rdlq, rerr, rok := fs_tenure_policy_resolve(t, group, decl_max, decl_dlq)
			t.mu.unlock()
			if !rok {
				fs_error_locked(mut srv, c.id, stream, rerr)
				return
			}
			eff_max = rmax
			eff_dlq = rdlq
		}
	} else if group != '' {
		j, jerr, jok := store.jrn_get_open(mount.journal_elem)
		if !jok {
			fs_error_locked(mut srv, c.id, stream, jerr)
			return
		}
		committed = fab_load_committed(j, sname, group)
		rmax, rdlq, rerr, rok := fab_policy_resolve(j, sname, group, decl_max, decl_dlq)
		if !rok {
			fs_error_locked(mut srv, c.id, stream, rerr)
			return
		}
		eff_max = rmax
		eff_dlq = rdlq
	}
	mut cursor := i64(1)
	if req.has_attr('from') {
		// §5.3 (#560): a group's resume point is the COMMITTED offset —
		// authoritative server-side state. A client-supplied cursor could
		// skip past uncommitted events for the whole group (data loss) or
		// silently rewind it; both are operator actions, not client whims.
		if group != '' {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
				'E_FABRIC_WIRE: from= is refused on a group subscription — the committed offset is the resume point (xsp.md §5.3)'))
			return
		}
		cursor = req.attr('from').i64()
		if cursor < 1 {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
				'E_FABRIC_WIRE: from= must be ≥ 1'))
			return
		}
	} else if group != '' {
		cursor = committed + 1
	}
	// §5.2 (#560): the client-declared credit window. Group subs clamp to
	// the server's pending-window ceiling; observe subs start with a full
	// credit balance (undeclared observe stays unbounded — the pre-§5
	// replay contract).
	mut window := 0
	if req.has_attr('window') {
		window = int(req.attr('window').i64())
		if window < 1 {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
				'E_FABRIC_WIRE: window= must be ≥ 1'))
			return
		}
		if window > srv.cfg.pending_window {
			window = srv.cfg.pending_window
		}
	}
	srv.next_sub++
	mut s := &FsSub{
		id:             srv.next_sub
		conn_id:        c.id
		tenant:         c.tenant
		stream:         sname
		pattern:        pat
		group:          group
		observe:        observe
		active:         true
		cursor:         cursor
		committed:      committed
		max_deliveries: eff_max
		dlq:            eff_dlq
		window:         window
		credits:        i64(window)
	}
	srv.subs[s.id] = s
	fs_subs_moved_locked(mut srv)
	mut assigned := true
	if group != '' {
		key := fs_assign_key(c.tenant, sname, group)
		holder := srv.assigns[key] or { -1 }
		if holder == -1 || holder !in srv.subs {
			srv.assigns[key] = s.id
		}
		assigned = (srv.assigns[key] or { -1 }) == s.id
	}
	mut attrs := [
		bus_attr_int('id', s.id),
		bus_attr('stream', sname),
	]
	if group != '' {
		attrs << bus_attr('group', group)
		attrs << bus_attr_bool('assigned', assigned)
	}
	if observe {
		attrs << bus_attr_bool('observe', true)
	}
	// #605: the stream's head seq rides the reply, so a replay consumer can
	// stop exactly at the head instead of probing for an empty batch (one
	// receive deadline saved per boot). 0 = empty stream.
	mut head := i64(0)
	if hn := store.journal_stdlib_builtin('journal-head', [mount.journal_elem, bus_str(sname)]) {
		if hn.is_element() && hn.element().name == 'entry' {
			head = hn.element().attr('seq').i64()
		}
	}
	attrs << bus_attr_int('head', head)
	fs_reply_locked(mut srv, c.id, stream, cx.mk_element(cx.Element{
		name:  'fabric-sub'
		attrs: attrs
	}))
	fs_pump_request_locked(mut srv, s.id)
	fs_follow_ensure_locked(mut srv, c.tenant, sname, head)
	if group != '' {
		fs_tenure_ensure_locked(mut srv, c.tenant, sname, group)
		if mount.placed {
			fs_tenure_want_locked(mut srv, c.tenant, sname, group, decl_max, decl_dlq)
		}
	}
}

// ── §10.1 followers (cx-platform-fabric#5) ─────────────────────────────────
//
// On a placement mount other nodes append to the streams this node delivers.
// One follower thread per (tenant, stream) with live durable subscriptions
// here reads the stream by a waiting read (journal.md §3.3 `since … {wait-ms:
// 1000}`) on a handle of its own, and queues a pump for every subscription
// on the stream each time it wakes: on entries, or at the wait's end while a
// subscription's cursor is at or below the head the follower has seen (a
// pump that read a lagging voter is pumped again after
// fs_follow_behind_wait_ms, see fs_follow_wait_locked). It ends
// when the stream has no durable subscription on this node, or at shutdown.

const fs_follow_wait_ms = '1000'

// fs_follow_behind_wait_ms is the follower's wait while a subscription on
// its stream is behind the head it saw: the pump it queued read a voter that
// had not applied those entries yet (the mount handle reads at the replica
// profile, journal.md §3.3), so it pumps again after this short wait instead
// of waiting out fs_follow_wait_ms for an entry past that head.
const fs_follow_behind_wait_ms = '5'

// fs_follow_wait_locked names the follower's next wait (srv.mu held): the
// short one while an active durable subscription on (tenant, sname) has its
// cursor at or below `seen` and could be sent an entry now (room in its
// window or credits; for a group, its node's assignment and, on a placement
// mount, the tenure); fs_follow_wait_ms otherwise. A subscription with no
// room is pumped by its ack or credit frame, not by the follower.
fn fs_follow_wait_locked(srv &FabricServer, tenant string, sname string, seen i64) string {
	for _, s in srv.subs {
		if !s.active || s.channel != '' || s.tenant != tenant || s.stream != sname
			|| s.cursor > seen {
			continue
		}
		if s.group != '' {
			key := fs_assign_key(s.tenant, s.stream, s.group)
			if (srv.assigns[key] or { -1 }) != s.id || !fs_tenure_held_locked(srv, s.tenant, key) {
				continue
			}
			eff := if s.window > 0 { s.window } else { srv.cfg.pending_window }
			if eff - s.inflight.len <= 0 {
				continue
			}
		} else if s.window > 0 && s.credits <= 0 {
			continue
		}
		return fs_follow_behind_wait_ms
	}
	return fs_follow_wait_ms
}

fn fs_follow_ensure_locked(mut srv FabricServer, tenant string, sname string, head i64) {
	mount := srv.mounts[tenant] or { return }
	if !mount.placed {
		return
	}
	key := '${tenant}\x00${sname}'
	if key in srv.follows {
		return
	}
	srv.follows[key] = true
	spawn fs_follow(mut srv, tenant, sname, mount.jopen.clone(), head)
}

fn fs_follow_live_locked(srv &FabricServer, tenant string, sname string) bool {
	for _, s in srv.subs {
		if s.active && s.tenant == tenant && s.stream == sname {
			return true
		}
	}
	return false
}

fn fs_follow(mut srv FabricServer, tenant string, sname string, jopen []cx.Node, head i64) {
	key := '${tenant}\x00${sname}'
	mut jn := bus_null()
	mut opened := false
	mut seen := head
	mut wait := fs_follow_wait_ms
	defer {
		if opened {
			_ := store.journal_stdlib_builtin('journal-close', [jn]) or { bus_null() }
		}
	}
	for {
		if store.svc_shutdown_requested() {
			return
		}
		srv.mu.@lock()
		if !fs_follow_live_locked(srv, tenant, sname) {
			srv.follows.delete(key)
			srv.mu.unlock()
			return
		}
		srv.mu.unlock()
		if !opened {
			jn = store.journal_stdlib_builtin('journal-open', jopen) or { bus_null() }
			if is_err_value(jn) || !jn.is_element() {
				eprintln('cx fabric-serve: follower of "${sname}" could not open its journal: ${render_canonical(jn)}')
				time.sleep(500 * time.millisecond)
				continue
			}
			opened = true
		}
		r := store.journal_stdlib_builtin('journal-since', [jn, bus_int(seen + 1), bus_str(sname),
			cx.mk_map([session_kv('wait-ms', bus_str(wait))])]) or { bus_null() }
		if is_err_value(r) {
			time.sleep(100 * time.millisecond)
			continue
		}
		if r.is_element() {
			for item in r.element().items {
				if item.is_element() && item.element().name == 'entry' {
					for a in item.element().attrs {
						if a.name == 'seq' {
							q := cx.scalar_value_str_public(a.value).i64()
							if q > seen {
								seen = q
							}
						}
					}
				}
			}
		}
		srv.mu.@lock()
		for sid, s in srv.subs {
			if s.active && s.tenant == tenant && s.stream == sname && s.cursor <= seen {
				fs_pump_request_locked(mut srv, sid)
			}
		}
		srv.mu.unlock()
		fs_drain_pumps(mut srv)
		srv.mu.@lock()
		wait = fs_follow_wait_locked(srv, tenant, sname, seen)
		srv.mu.unlock()
	}
}

// fs_subscribe_transient_locked registers a transient-plane subscription:
// fan-out-now on emit, latest-wins, no history/cursor/ack (§6/§12). The
// channel key is tenant-prefixed structurally (§19.4).
fn fs_subscribe_transient_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	label := req.attr('channel')
	if req.attr('group') != '' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_group,
			'E_FABRIC_GROUP: transient channels take no group (no offsets, no ack)'))
		return
	}
	if !fs_granted(&srv.cfg, c.principal, 'observe', label) {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: "${c.principal}" holds no observe grant on channel "${label}"'))
		return
	}
	pat_node := fs_pattern_child(req) or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: subscribe needs a [pattern …] child (bus.md §2.2 data forms)'))
		return
	}
	pat, perr, pok := bus_compile_pattern(pat_node)
	if !pok {
		fs_error_locked(mut srv, c.id, stream, perr)
		return
	}
	// Stream 7 F7: a transient subscription MAY declare a credit window
	// (xsp.md §5.2 — at zero the server MUST stop pushing). Undeclared
	// (window=0) keeps the unbounded fan-out-now contract byte-identically.
	mut twindow := 0
	if req.has_attr('window') {
		twindow = int(req.attr('window').i64())
		if twindow < 1 {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
				'E_FABRIC_WIRE: window= must be >= 1 when declared'))
			return
		}
	}
	srv.next_sub++
	mut s := &FsSub{
		id:      srv.next_sub
		conn_id: c.id
		tenant:  c.tenant
		channel: '${c.tenant}/${label}'
		label:   label
		pattern: pat
		active:  true
		window:  twindow
		credits: i64(twindow)
	}
	srv.subs[s.id] = s
	fs_subs_moved_locked(mut srv)
	fs_reply_locked(mut srv, c.id, stream, cx.mk_element(cx.Element{
		name:  'fabric-sub'
		attrs: [
			bus_attr_int('id', s.id),
			bus_attr('channel', label),
		]
	}))
}

fn fs_pattern_child(req cx.Element) ?cx.Node {
	for it in req.items {
		if it.is_element() && it.element().name == 'pattern' && it.element().items.len > 0 {
			p := it.element().items[0]
			// a head-name pattern arrives off parsed request TEXT as element
			// content (a TextNode); bus_compile_pattern reads scalars.
			if p.is_text_node() {
				return bus_str(p.text_node().value)
			}
			return p
		}
	}
	return none
}

// fs_pattern_matches applies the wire pattern forms (atom / terminal-.* glob
// / head). Predicate patterns cannot arrive here — a fn value has no data-bin
// encoding — so .pred is structurally unreachable and matches nothing.
fn fs_pattern_matches(pat BusPattern, msg cx.Node) bool {
	match pat.kind {
		.all {
			return true
		}
		.atom {
			topic := bus_topic_of(msg) or { return false }
			if pat.glob {
				return topic == pat.text || topic.starts_with(pat.text + '.')
			}
			return topic == pat.text
		}
		.head {
			if msg.is_element() {
				return msg.element().name == pat.text
			}
			return false
		}
		.pred {
			return false
		}
	}
}

// fs_ack_locked commits a group offset cumulatively through seq (§19.5),
// persists it as store data through the journal's own store (§9), releases
// the acked in-flight window and pumps the freed room — the log-is-the-buffer
// catch-up path (§19.2).
fn fs_ack_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	seq := req.attr('seq').i64()
	sid := fs_sub_id(req) or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_handle,
			'E_FABRIC_HANDLE: unknown subscription id ${req.attr('sub')}'))
		return
	}
	mut s := srv.subs[sid] or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_handle,
			'E_FABRIC_HANDLE: unknown subscription id ${sid}'))
		return
	}
	if s.conn_id != c.id {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: subscription ${sid} belongs to another connection'))
		return
	}
	if s.observe {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_observe_only,
			'E_FABRIC_OBSERVE_ONLY: ack on an observe subscription (observe is read-only)'))
		return
	}
	if s.group == '' || s.channel != '' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_group,
			'E_FABRIC_GROUP: ack needs a group subscription (no group, no committable offset)'))
		return
	}
	if !req.has_attr('seq') || seq < 0 {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_offset,
			'E_FABRIC_OFFSET: ack needs seq= ≥ 0'))
		return
	}
	// §9.1 (cx-platform-connector#50): an ack that moves the offset re-arms
	// the head-of-tail charge past it. An entry this subscription already
	// pushed above the new offset is in the consumer's hands: the lowest one
	// is charged NOW (recorded with the commit, never dead-lettered here — the
	// next consumer life's gate does that once its count is past the max);
	// with nothing in flight the next entry pushed is gated at its push.
	rearm := seq > s.committed && s.max_deliveries > 0
	mut low := i64(0)
	if rearm {
		for q in s.inflight {
			if q > seq && (low == 0 || q < low) {
				low = q
			}
		}
	}
	charge := if low > 0 && low != s.charged { low } else { i64(0) }
	if seq > s.committed && (srv.mounts[s.tenant] or { return }).placed {
		// §10.1: the holder's record with the new offset, at the tenure
		// stream's head; a deposed holder's commit is refused
		cerr := fs_tenure_commit_locked(mut srv, s.tenant, s.stream, s.group, seq, charge,
			s.max_deliveries)
		if is_err_value(cerr) {
			s.inflight = []i64{}
			fs_error_locked(mut srv, c.id, stream, cerr)
			return
		}
		s.committed = seq
	} else if seq > s.committed {
		mount := srv.mounts[s.tenant] or { return }
		j, jerr, jok := store.jrn_get_open(mount.journal_elem)
		if !jok {
			fs_error_locked(mut srv, c.id, stream, jerr)
			return
		}
		s.committed = seq
		fab_persist_committed(j, s.stream, s.group, seq)
		if charge > 0 {
			fab_charge_delivery(j, s.stream, s.group, charge)
		}
	}
	if rearm {
		s.counted = low > 0
		if charge > 0 {
			s.charged = charge
		}
	}
	s.inflight = s.inflight.filter(it > seq)
	fs_reply_locked(mut srv, c.id, stream, bus_null())
	fs_pump_request_locked(mut srv, sid)
}

// fs_unsubscribe_locked releases ONE subscription the connection owns
// (fabric.md §13.1, RULED: UNSUB-1): the subscription is deactivated and
// dropped, and a group stream it held is handed to a group sibling exactly as
// a disconnect hands it (fs_failover_locked with no deposed holder — the
// successor reloads the committed offset and redelivers the uncommitted tail,
// §19.3; with no sibling the assignment is simply free, and the group's next
// subscriber takes it). The connection stays open. A subscription another
// connection owns refuses E_FABRIC_DENIED and is left exactly as it was; an id
// that is not a subscription — never issued, or already released — refuses
// E_FABRIC_HANDLE, so a second unsubscribe of one id is a refusal, never a
// second release.
fn fs_unsubscribe_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	if !req.has_attr('sub') {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: unsubscribe needs sub= (the subscription id)'))
		return
	}
	sid := fs_sub_id(req) or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_handle,
			'E_FABRIC_HANDLE: unknown subscription id ${req.attr('sub')}'))
		return
	}
	mut s := srv.subs[sid] or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_handle,
			'E_FABRIC_HANDLE: unknown subscription id ${req.attr('sub')}'))
		return
	}
	if s.conn_id != c.id {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: subscription ${sid} belongs to another connection'))
		return
	}
	// #15: a poll still held on it is answered (nothing more comes for it)
	fs_send_holds_locked(mut srv, mut s, false)
	s.active = false
	s.inflight = []i64{}
	srv.subs.delete(sid)
	fs_subs_moved_locked(mut srv)
	mut freed := ''
	if s.group != '' && s.channel == '' {
		key := fs_assign_key(s.tenant, s.stream, s.group)
		if (srv.assigns[key] or { -1 }) == sid {
			srv.assigns.delete(key)
			freed = key
		}
	}
	fs_reply_locked(mut srv, c.id, stream, bus_null())
	if freed != '' {
		fs_failover_locked(mut srv, freed, -1)
	}
}

// fs_emit_locked publishes on a transient channel — the EMBEDDED latest-wins
// slot (read serves from it) plus fan-out-now event frames to live matching
// subscribers (§6/§12). Best-effort by contract: no history, no ack.
fn fs_emit_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	label := req.attr('channel')
	if label == '' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: emit needs channel='))
		return
	}
	if !fs_granted(&srv.cfg, c.principal, 'publish', label) {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: "${c.principal}" holds no publish grant on channel "${label}"'))
		return
	}
	value := fs_emit_value(req) or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: emit needs a [value …] child'))
		return
	}
	fs_emit_granted_locked(mut srv, mut c, stream, label, value)
}

// fs_emit_scanned_locked — the emit turn of a request its reader scanned
// (fs_pre_scan_emit: `pre` holds the channel, the value, the event frame and
// the reply); the checks and their order are fs_emit_locked's, what it sends
// and to whom fs_emit_granted_locked's.
//
// cx-platform-fabric#11: every emit worked out again, under the lock every
// publisher's turn takes, what only a subscribe or an unsubscribe changes —
// the grant (a map of principals and a walk of its rows), the channel key (a
// string made), the mount (a map), the channel's subscribers (a walk of
// EVERY subscription with a string compare each, the ids into an array that
// grew as it filled), then each subscriber and each subscriber's connection
// by id (two maps a send), and it called the embedded emit through an
// argument array, a key node and the fabric handle's number read from its
// text. With ten publishers the turns under the lock were the whole row: ten
// readers 72 % of their time waiting for it (box-p p1 prof-V). The turn keeps
// what its connection's last emit on the channel worked out
// (fs_emit_targets_locked) and sends to the connections it holds.
fn fs_emit_scanned_locked(mut srv FabricServer, mut c FsConn, pre FsPre) {
	if c.em_gen != srv.subs_gen || c.em_label != pre.ev_label {
		fs_emit_targets_locked(mut srv, mut c, pre.ev_label)
	}
	if !c.em_ok {
		fs_error_locked(mut srv, c.id, pre.stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: "${c.principal}" holds no publish grant on channel "${pre.ev_label}"'))
		return
	}
	if isnil(c.em_mount) {
		fs_error_locked(mut srv, c.id, pre.stream, mk_err(fab_err_tenant,
			'E_FABRIC_TENANT: no fabric mounted for tenant "${c.tenant}"'))
		return
	}
	if !isnil(c.em_fab) && c.em_fab.open && !isnil(c.em_slot) {
		// fabric_emit's effect, the fabric in hand: the channel's latest
		// value is this one, kept as its text in the event frame
		// (FabLatest) — a node is made of it when it is read
		mut l := c.em_slot
		l.frame = pre.ev_frame
		l.at = pre.val_at
		l.len = pre.val_len
		l.live = true
	} else {
		v := fs_pre_value(pre) or {
			fs_error_locked(mut srv, c.id, pre.stream, mk_err(fab_err_wire, 'E_FABRIC_WIRE: emit needs a [value …] child'))
			return
		}
		srv.value_parses++
		r := fabric_emit_latest(c.em_mount.fab_elem, c.em_key, v)
		if is_err_value(r) {
			fs_error_locked(mut srv, c.id, pre.stream, r)
			return
		}
	}
	if pre.reply.len > 0 {
		if voidptr(srv.racc_conn) == voidptr(c) {
			unsafe { srv.racc.push_many(pre.reply.data, pre.reply.len) }
		} else {
			fs_send_conn_locked(mut srv, mut c, pre.reply, -1)
		}
	} else {
		fs_reply_locked(mut srv, c.id, pre.stream, bus_null())
	}
	mut val := FsVal{
		frame: pre.ev_frame
		at:    pre.val_at
		len:   pre.val_len
		head:  pre.val_head
		label: pre.ev_label
	}
	fs_fan_out_subs_locked(mut srv, c.em_targets, c.em_conns, mut val, pre.ev_label, pre.ev_frame)
}

// FsVal — an emit's value on its way to its subscribers: a node (`has`), or
// a scanned emit's — its canonical text, the `len` octets at `at` of `frame`
// (the event frame for `label` at no drops), and its head name. A scanned
// value is an element of string attributes and element children
// (fs_pre_scan_emit), so its topic is its head name (bus_topic_of: no
// leading atom) and a subscription's pattern is asked of the name; the node
// is made only for a frame that cannot be cut from the text (get).
struct FsVal {
mut:
	has   bool
	made  bool // the node was made from the text (get)
	node  cx.Node
	frame []u8
	at    int
	len   int
	head  string
	label string
}

// get — the value's node, made from its text at the first ask
fn (mut v FsVal) get() ?cx.Node {
	if v.has {
		return v.node
	}
	n := fab_value_of_text(v.frame, v.at, v.len)?
	v.made = true
	v.node = n
	v.has = true
	return n
}

// fs_val_takes — whether pattern `pat` takes a scanned value whose head name
// is `head` (fs_pattern_matches of the node it stands for)
fn fs_val_takes(pat BusPattern, head string) bool {
	match pat.kind {
		.all {
			return true
		}
		.atom {
			if head == pat.text {
				return true
			}
			return pat.glob && head.len > pat.text.len && head[pat.text.len] == `.`
				&& head.starts_with(pat.text)
		}
		.head {
			return head == pat.text
		}
		.pred {
			return false
		}
	}
}

// fs_sub_holds — the windowed subscription holds a value it missed
fn fs_sub_holds(s &FsSub) bool {
	if s.held_frame.len > 0 {
		return true
	}
	if _ := s.held {
		return true
	}
	return false
}

// fs_sub_hold — the subscription holds `val` (the one it held is replaced)
fn fs_sub_hold(mut s FsSub, val &FsVal) {
	if val.has {
		s.held = val.node
		s.held_frame = []u8{}
		return
	}
	s.held = none
	s.held_frame = val.frame
	s.held_at = val.at
	s.held_len = val.len
	s.held_head = val.head
	s.held_label = val.label
}

// fs_sub_take_held — what the subscription holds (fs_sub_holds), taken
fn fs_sub_take_held(mut s FsSub) FsVal {
	if s.held_frame.len > 0 {
		v := FsVal{
			frame: s.held_frame
			at:    s.held_at
			len:   s.held_len
			head:  s.held_head
			label: s.held_label
		}
		s.held_frame = []u8{}
		return v
	}
	mut v := FsVal{}
	if n := s.held {
		v.node = n
		v.has = true
	}
	s.held = none
	return v
}

// fs_sub_held — the node of what the subscription holds (none: nothing)
fn fs_sub_held(s &FsSub) ?cx.Node {
	if s.held_frame.len > 0 {
		return fab_value_of_text(s.held_frame, s.held_at, s.held_len)
	}
	return s.held
}

// fs_event_frame_dropped — the event frame of `frame`'s label and value at
// `dropped` drops (dropped > 0): `frame` is the event frame at no drops whose
// value's text begins at octet `at`, and ` dropped=<n>` goes in before the
// space that leads the value — octet for octet what fs_event_payload renders
// (channel, then dropped, then the value)
fn fs_event_frame_dropped(frame []u8, at int, dropped i64) []u8 {
	d := ' dropped=${dropped}'
	cut := at - 1
	mut out := []u8{len: frame.len + d.len}
	unsafe {
		mut o := &u8(out.data)
		vmemcpy(o, frame.data, cut)
		vmemcpy(o + cut, d.str, d.len)
		vmemcpy(o + cut + d.len, &u8(frame.data) + cut, frame.len - cut)
		n := u32(out.len - 17)
		o[13] = u8(n >> 24)
		o[14] = u8(n >> 16)
		o[15] = u8(n >> 8)
		o[16] = u8(n)
	}
	return out
}

// fs_emit_targets_locked works out, for connection `c` and emit channel
// `label`, what an emit's turn needs that only a subscription's coming or
// going changes (FsConn.em_*): the publish grant, the channel's key, the
// tenant's mount (nil: none), and the live transient subscriptions on the
// channel with their connections, in srv.subs order — the order
// fs_emit_granted_locked sends in. Whether a subscription's pattern takes a
// value is asked a value (fs_fan_out_subs_locked).
fn fs_emit_targets_locked(mut srv FabricServer, mut c FsConn, label string) {
	srv.target_lists++
	c.em_label = label
	c.em_gen = srv.subs_gen
	c.em_ok = fs_granted(&srv.cfg, c.principal, 'publish', label)
	c.em_key = '${c.tenant}/${label}'
	c.em_mount = srv.mounts[c.tenant] or { unsafe { nil } }
	c.em_fab = unsafe { nil }
	if !isnil(c.em_mount) {
		c.em_fab = fabric_open_state(c.em_mount.fab_elem) or { unsafe { nil } }
	}
	c.em_slot = unsafe { nil }
	if !isnil(c.em_fab) {
		c.em_slot = fab_latest_slot(mut c.em_fab, c.em_key)
	}
	c.em_targets = []&FsSub{}
	c.em_conns = []&FsConn{}
	for _, s in srv.subs {
		if s.active && s.channel == c.em_key {
			tc := srv.conns[s.conn_id] or { continue }
			c.em_targets << s
			c.em_conns << tc
		}
	}
}

// fs_emit_granted_locked — an emit's turn from its channel and value, the
// publish grant held: the latest value kept, the reply, the fan-out
fn fs_emit_granted_locked(mut srv FabricServer, mut c FsConn, stream i64, label string, value cx.Node) {
	mount := srv.mounts[c.tenant] or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_tenant,
			'E_FABRIC_TENANT: no fabric mounted for tenant "${c.tenant}"'))
		return
	}
	key := '${c.tenant}/${label}'
	r := fabric_emit([mount.fab_elem, bus_str(key), value])
	if is_err_value(r) {
		fs_error_locked(mut srv, c.id, stream, r)
		return
	}
	if srv.pre.reply.len > 0 {
		fs_send_locked(mut srv, c.id, srv.pre.reply)
	} else {
		fs_reply_locked(mut srv, c.id, stream, bus_null())
	}
	// fan-out-now to live matching transient subscribers.
	mut targets := []int{}
	for sid, s in srv.subs {
		if s.active && s.channel == key && fs_pattern_matches(s.pattern, value) {
			targets << sid
		}
	}
	fs_fan_out_seeded_locked(mut srv, targets, value, srv.pre.ev_label, srv.pre.ev_frame)
}

// fs_fan_out_locked gives `value` to each live transient subscriber in
// `targets` (fan-out-now, fabric.md §12): one frame per distinct payload
// (the subscriber's label and its drop count), each subscriber given it with
// its own stream id.
fn fs_fan_out_locked(mut srv FabricServer, targets []int, value cx.Node) {
	fs_fan_out_seeded_locked(mut srv, targets, value, '', []u8{})
}

// fs_fan_out_seeded_locked — fs_fan_out_locked starting from `seed`, the
// event frame its reader rendered for `label` at no drops (fs_pre_parse)
fn fs_fan_out_seeded_locked(mut srv FabricServer, targets []int, value cx.Node, label string, seed []u8) {
	// cx-platform-fabric#11: the emit's frame cache (a map) is made at the
	// first subscriber that needs a frame other than the seed — another
	// label or a drop count; an emit whose subscribers all take the frame
	// its reader rendered makes none
	mut frames := &FsFrameCache(unsafe { nil })
	mut val := FsVal{
		has:  true
		node: value
	}
	for sid in targets {
		mut s := srv.subs[sid] or { continue }
		mut tc := srv.conns[s.conn_id] or { continue }
		frames = fs_fan_out_one_locked(mut srv, mut s, mut tc, mut val, label, seed, frames)
	}
}

// fs_fan_out_subs_locked — fs_fan_out_seeded_locked for the subscriptions
// and connections a scanned emit's turn holds (fs_emit_targets_locked: live
// subscriptions on the emit's channel); a subscription whose pattern does
// not take `value` is passed over, as fs_emit_granted_locked leaves it out
// of its targets. The value's topic is read once an emit, not once a
// subscriber.
fn fs_fan_out_subs_locked(mut srv FabricServer, subs []&FsSub, conns []&FsConn, mut val FsVal, label string, seed []u8) {
	mut frames := &FsFrameCache(unsafe { nil })
	mut topic := ''
	mut topic_read := 0 // 1: `topic` is the value's topic, 2: it has none
	for k in 0 .. subs.len {
		mut s := unsafe { subs[k] }
		if !s.active {
			continue
		}
		if !val.has {
			// a scanned value: its pattern is asked of its head name
			if s.pattern.kind != .all && !fs_val_takes(s.pattern, val.head) {
				continue
			}
			mut tc := unsafe { conns[k] }
			frames = fs_fan_out_one_locked(mut srv, mut s, mut tc, mut val, label, seed, frames)
			continue
		}
		value := val.node
		if s.pattern.kind == .atom {
			if topic_read == 0 {
				if t := bus_topic_of(value) {
					topic = t
					topic_read = 1
				} else {
					topic_read = 2
				}
			}
			if topic_read == 2 {
				continue
			}
			if topic != s.pattern.text
				&& !(s.pattern.glob && topic.starts_with(s.pattern.text + '.')) {
				continue
			}
		} else if !fs_pattern_matches(s.pattern, value) {
			continue
		}
		mut tc := unsafe { conns[k] }
		frames = fs_fan_out_one_locked(mut srv, mut s, mut tc, mut val, label, seed, frames)
	}
}

// fs_fan_out_one_locked gives `value` to subscription `s` on connection `tc`
// (one target of a fan-out); `frames_in` is the emit's frame cache so far
// (nil: none made), answered as it stands after this target
fn fs_fan_out_one_locked(mut srv FabricServer, mut s FsSub, mut tc FsConn, mut val FsVal, label string, seed []u8, frames_in &FsFrameCache) &FsFrameCache {
	mut frames := unsafe { frames_in }
	// Stream 7 F7 (#714 item 6): a windowed transient subscription at
	// zero credits gets NO push (xsp.md §5.2). Latest-wins (§12): it
	// holds the newest value it missed — a newer one replaces it, and the
	// replaced one is the drop it COUNTS; the cumulative count rides every
	// later delivery, and its next credit sends the held value.
	if s.window > 0 && s.credits <= 0 {
		if fs_sub_holds(s) {
			s.dropped++
		}
		fs_sub_hold(mut s, val)
		return frames
	}
	mut b := unsafe { seed }
	if seed.len == 0 || s.dropped != 0 || s.label != label {
		if isnil(frames) {
			frames = &FsFrameCache{
				val: *val
			}
			srv.fan_caches++
			if seed.len > 0 {
				frames.frames['0 ${label}'] = seed
			}
		}
		made := frames.val.made
		b = frames.one(s.label, s.dropped, i64(s.id)) or { return frames }
		if !made && frames.val.made {
			srv.value_parses++
		}
	}
	if s.window > 0 {
		s.credits--
	}
	fs_send_conn_locked(mut srv, mut tc, b, i64(s.id))
	return frames
}

// fs_credit_locked grants `grant` credits to subscription `sub_id` (xsp.md
// §5.2): a transient one holding the newest value it missed at zero credits
// is sent it first (fabric.md §12, latest-wins); a durable one is pumped.
fn fs_credit_locked(mut srv FabricServer, sub_id int, grant i64) {
	mut s := srv.subs[sub_id] or { return }
	s.credits += grant
	if s.credits > 0 && fs_sub_holds(s) {
		mut frames := FsFrameCache{
			val: fs_sub_take_held(mut s)
		}
		if !frames.val.has && frames.val.label == s.label {
			// held as the text of its event frame at no drops
			frames.frames['0 ${s.label}'] = frames.val.frame
		}
		b := frames.frame(s.label, s.dropped, i64(sub_id)) or { return }
		if frames.val.made {
			srv.value_parses++
		}
		s.credits--
		fs_send_locked(mut srv, s.conn_id, b)
	}
	fs_pump_request_locked(mut srv, sub_id)
}

// FsFrameCache — one emit's event frames (cx-platform-fabric#11): the
// `[channel-value channel=<label> dropped=<n>? <value>]` frame is encoded once
// per distinct label and drop count, and each subscriber gets it with its own
// stream id (fs_frame_for_stream), byte for byte the frame
// xsp_text_frame_bytes builds for that stream.
struct FsFrameCache {
mut:
	val     FsVal
	frames  map[string][]u8
	encoded int
}

// one — the one frame for `label` and `dropped`, encoded at its first ask
// (for stream `sid`); every subscriber is sent this array, its writer writing
// the subscriber's stream id into its own copy (fs_send_stream_locked). A
// scanned value's frame at a drop count is cut from its frame at none
// (fs_event_frame_dropped); for another label its node is made (FsVal.get).
fn (mut fc FsFrameCache) one(label string, dropped i64, sid i64) ?[]u8 {
	key := '${dropped} ${label}'
	if b := fc.frames[key] {
		return b
	}
	if !fc.val.has && dropped > 0 && label == fc.val.label && fc.val.at > 17 {
		b := fs_event_frame_dropped(fc.val.frame, fc.val.at, dropped)
		fc.encoded++
		fc.frames[key] = b
		return b
	}
	v := fc.val.get()?
	b := fs_text_frame_bytes('event', sid, fs_event_payload(label, dropped, v))?
	fc.encoded++
	fc.frames[key] = b
	return b
}

// frame — a copy of `one` naming stream `sid`
fn (mut fc FsFrameCache) frame(label string, dropped i64, sid i64) ?[]u8 {
	b := fc.one(label, dropped, sid)?
	return fs_frame_for_stream(b, sid)
}

// fs_event_payload — the `[channel-value channel=<label> dropped=<n>? <value>]`
// payload of a transient event frame
fn fs_event_payload(label string, dropped i64, value cx.Node) cx.Node {
	mut pattrs := [bus_attr('channel', label)]
	if dropped > 0 {
		pattrs << bus_attr_int('dropped', dropped)
	}
	return cx.mk_element(cx.Element{
		name:  'channel-value'
		attrs: pattrs
		items: [value]
	})
}

// fs_frame_for_stream — a copy of the XSP frame `b` naming stream `sid`: the
// stream id is the 8 bytes after the version and type bytes, big-endian
// (xsp.md §2), and nothing else in a frame depends on it.
fn fs_frame_for_stream(b []u8, sid i64) []u8 {
	mut out := b.clone()
	v := u64(sid)
	for i in 0 .. 8 {
		out[2 + i] = u8(v >> (u64(7 - i) * 8))
	}
	return out
}

// fs_read_channel_locked serves a transient channel's latest value — the
// embedded read verbatim (the empty node-set on a never-published channel:
// absence, never null).
fn fs_read_channel_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	label := req.attr('channel')
	if label == '' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: read needs channel='))
		return
	}
	if !fs_granted(&srv.cfg, c.principal, 'observe', label) {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: "${c.principal}" holds no observe grant on channel "${label}"'))
		return
	}
	mount := srv.mounts[c.tenant] or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_tenant,
			'E_FABRIC_TENANT: no fabric mounted for tenant "${c.tenant}"'))
		return
	}
	r := fabric_read([mount.fab_elem, bus_str('${c.tenant}/${label}')])
	if is_err_value(r) {
		fs_error_locked(mut srv, c.id, stream, r)
		return
	}
	// a never-published channel reads as the empty node-set — the canonical
	// text `()` rides the wire verbatim (absence, never null; the embedded
	// contract unchanged).
	fs_reply_locked(mut srv, c.id, stream, r)
}

// ── §12.1 request-reply (calls routed between client connections) ─────────

// fs_respond_locked registers this connection as the responder for a
// transient channel — sticky-exclusive per (tenant, channel): a second
// respond while the holder lives refuses; connection death frees the
// channel (fs_close_conn_locked). Grant: `consume` on the channel (§11).
fn fs_respond_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	label := req.attr('channel')
	if label == '' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: respond needs channel='))
		return
	}
	if !fs_granted(&srv.cfg, c.principal, 'consume', label) {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: "${c.principal}" holds no consume grant on channel "${label}"'))
		return
	}
	key := '${c.tenant}/${label}'
	if held := srv.resp_chan[key] {
		if held in srv.resp {
			fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_responder,
				'E_FABRIC_RESPONDER: channel "${label}" already has a live responder (sticky-exclusive, §12.1)'))
			return
		}
	}
	srv.next_resp++
	r := &FsResponder{
		id:      srv.next_resp
		conn_id: c.id
		tenant:  c.tenant
		label:   label
	}
	srv.resp[r.id] = r
	srv.resp_chan[key] = r.id
	fs_reply_locked(mut srv, c.id, stream, cx.mk_element(cx.Element{
		name:  'fabric-responder'
		attrs: [
			bus_attr_int('id', r.id),
			bus_attr('channel', label),
		]
	}))
}

// fs_request_locked routes one call: the request pushes to the responder's
// connection as a `request` frame under a server-assigned correlation
// stream-id; the requester gets NOTHING now — its reply arrives when the
// responder answers (fs_route_rr_answer_locked) or the pending call expires
// (sweeper). The sequencer never blocks on a responder. Grant: `publish` on
// the channel (§11).
fn fs_request_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	label := req.attr('channel')
	if label == '' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: request needs channel='))
		return
	}
	if !fs_granted(&srv.cfg, c.principal, 'publish', label) {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: "${c.principal}" holds no publish grant on channel "${label}"'))
		return
	}
	mut value := bus_null()
	mut has_value := false
	for it in req.items {
		if it.is_element() && it.element().name == 'value' && it.element().items.len > 0 {
			value = it.element().items[0]
			has_value = true
		}
	}
	if !has_value {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: request needs a [value …] child'))
		return
	}
	key := '${c.tenant}/${label}'
	rid := srv.resp_chan[key] or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_no_responder,
			'E_FABRIC_NO_RESPONDER: no live responder on channel "${label}"'))
		return
	}
	r := srv.resp[rid] or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_no_responder,
			'E_FABRIC_NO_RESPONDER: no live responder on channel "${label}"'))
		return
	}
	srv.next_corr++
	corr := srv.next_corr
	srv.pending[corr] = &FsPending{
		requester_conn:   c.id
		requester_stream: stream
		responder_conn:   r.conn_id
		created:          fs_now_ms()
	}
	push := cx.mk_element(cx.Element{
		name:  'fabric-request'
		attrs: [
			bus_attr_int('id', corr),
			bus_attr('channel', label),
		]
		items: [
			cx.mk_element(cx.Element{
				name:  'value'
				items: [value]
			}),
		]
	})
	b := fs_text_frame_bytes('request', corr, push) or { return }
	fs_send_locked(mut srv, r.conn_id, b)
}

// fs_route_rr_answer_locked routes a responder's reply/error frame back to
// the blocked requester by correlation id. An unknown correlation (already
// expired, requester gone) drops silently — a late answer is expected noise;
// a frame from a connection that is NOT the registered responder for the
// call is ignored (the spoof guard).
fn fs_route_rr_answer_locked(mut srv FabricServer, mut c FsConn, corr i64, fe cx.Element, is_error bool) {
	p := srv.pending[corr] or { return }
	if p.responder_conn != c.id {
		return
	}
	if el_attr_str(fe, 'binary') == 'true' {
		fs_error_locked(mut srv, c.id, corr, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: reply frames ride text canonical CX (binary=false)'))
		return
	}
	payload := xsp_payload_value(fe) or {
		fs_error_locked(mut srv, c.id, corr, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: reply frame has no payload'))
		return
	}
	text := arg_string(payload) or {
		fs_error_locked(mut srv, c.id, corr, mk_err(fab_err_wire,
			'E_FABRIC_WIRE: text reply payload must be a string of canonical CX'))
		return
	}
	mut node := bus_empty()
	if text.trim_space() != '' && text.trim_space() != '()' {
		parsed := cx.parse(text) or {
			fs_error_locked(mut srv, c.id, corr, mk_err(fab_err_wire,
				'E_FABRIC_WIRE: unparseable reply payload: ${err.msg()}'))
			return
		}
		if parsed.elements.len > 0 {
			node = parsed.elements[0]
		}
	}
	srv.pending.delete(corr)
	ftype := if is_error { 'error' } else { 'reply' }
	b := fs_text_frame_bytes(ftype, p.requester_stream, node) or { return }
	fs_send_locked(mut srv, p.requester_conn, b)
}

// ── delivery pump (push under the bounded pending window, §19.2) ──────────
//
// #642: the pump's journal READ + frame RENDER run OUTSIDE srv.mu. Before,
// every consumer ack re-pumped its subscription entirely under the daemon's
// global sequencer lock — the entry read + render (~36ms avg per turn at
// K=2000) made every publisher's dispatch wait behind every consumer's
// re-render, the measured shared ceiling of both legs (#617 traces).
//
// Shape: verb handlers (which hold srv.mu) REQUEST pumps
// (fs_pump_request_locked → srv.pump_q); the lock-free drain sites
// (fs_drain_pumps — called after srv.mu is released) run fs_pump, which
// alternates a LOCKED snapshot/apply phase with an UNLOCKED read+render
// phase. Per-sub `pumping`/`repump` flags guarantee a single pumper per
// subscription (a request that arrives mid-pump sets repump; the active
// pumper loops). The §9.1 policy gate stays in the LOCKED apply phase: it
// is the rare exhaustion path, its journal writes race concurrent acks if
// run unlocked (a mid-render ack could dead-letter an entry the client
// just acked), and its cost is not the hot leg. Lock order is
// srv.mu → journal.jmu everywhere; the unlocked render takes jmu alone.

// fs_pump_request_locked queues one subscription for delivery (caller holds
// srv.mu). Deduplicated; drained by fs_drain_pumps outside the lock.
fn fs_pump_request_locked(mut srv FabricServer, sub_id int) {
	if sub_id !in srv.pump_q {
		srv.pump_q << sub_id
	}
}

// fs_pump_resume — cx-platform-fabric#35: the pumps a connection's writer
// found stopped at the byte mark, queued and run (srv.mu not held by the caller)
fn fs_pump_resume(mut srv FabricServer, ids []int) {
	srv.mu.@lock()
	for id in ids {
		fs_pump_request_locked(mut srv, id)
	}
	srv.mu.unlock()
	fs_drain_pumps(mut srv)
}

// fs_drain_pumps runs every queued pump with srv.mu RELEASED between locked
// phases. Loops because a pump's apply phase can queue more (the DLQ
// cascade).
fn fs_drain_pumps(mut srv FabricServer) {
	for {
		srv.mu.@lock()
		srv.drain_looks++
		if srv.pump_q.len == 0 {
			srv.mu.unlock()
			return
		}
		ids := srv.pump_q.clone()
		srv.pump_q.clear()
		srv.mu.unlock()
		for id in ids {
			fs_pump(mut srv, id)
		}
	}
}

// ── mount rotation (#640 — segmentation + eviction on the served tier) ────
//
// `[rotate keep-n=N]` seals every stream of the requester's tenant mount at
// its own boundary (head−N) and moves the hot window to a fresh store
// (journal-rotate streams=all), then SWAPS the mount — per-op cost tracks
// the hot window from then on. The verb needs an explicit `rotate` grant
// (deny-by-default; nobody holds it implicitly). The heavy copy runs with
// srv.mu RELEASED (the #642 drain pattern); publishes are refused while the
// mount rotates (an append landing mid-copy would vanish on the swap), and
// the reply is deferred until the swap commits.

// ── retention policy (#636 — the policy layer over #640's mechanism) ──────
//
// A policy names, per stream, the HOT WINDOW the daemon keeps live and what
// becomes of what falls out of it. The sweeper evaluates head-vs-window and
// drives the SAME rotation path an operator's `[rotate]` drives — retention
// invents no log surgery, and every rotation invariant (committed floor,
// publish refusal, off-lock copy) holds identically.

// fs_retention_for returns the policy governing `stream` — an exact-name
// entry wins over the `*` default; none means the stream is unmanaged.
fn fs_retention_for(cfg &FabricServiceConfig, stream string) ?FabricRetention {
	mut star := ?FabricRetention(none)
	for r in cfg.retention {
		if r.stream == stream {
			return r
		}
		if r.stream == '*' {
			star = r
		}
	}
	return star
}

// fabric_retention_sweeper is the #636 policy tick: for each mount, evaluate
// every stream's head against its hot window and rotate when one exceeds it.
// A stream under legal hold is never rotated. The window that governs the
// rotation is the SMALLEST hot window among the streams due (a rotation
// seals every stream at head−keep-n, so a smaller window elsewhere must not
// over-seal a stream with a larger one — see fs_rotate_run's per-stream
// floor). A blocked rotation (a group behind the boundary) is not an error
// here: the sweeper logs it and retries next tick, because the consumer is
// expected to catch up.
pub fn fabric_retention_sweeper(mut srv FabricServer) {
	if srv.cfg.retention.len == 0 || srv.cfg.retention_sweep_ms <= 0 {
		return // no policy, or sweeping disabled (operator-driven rotate only)
	}
	for {
		if store.svc_shutdown_requested() {
			return
		}
		time.sleep(time.Duration(srv.cfg.retention_sweep_ms * time.millisecond))
		if store.svc_shutdown_requested() {
			return
		}
		srv.mu.@lock()
		mut tenants := []string{}
		for t, m in srv.mounts {
			if !m.rotating {
				tenants << t
			}
		}
		srv.mu.unlock()
		for tenant in tenants {
			fs_retention_tick(mut srv, tenant)
		}
	}
}

// fs_retention_tick evaluates one mount's streams and queues a rotation when
// a hot window is exceeded.
fn fs_retention_tick(mut srv FabricServer, tenant string) {
	srv.mu.@lock()
	mnt := srv.mounts[tenant] or {
		srv.mu.unlock()
		return
	}
	if mnt.rotating {
		srv.mu.unlock()
		return
	}
	jelem := mnt.journal_elem
	srv.mu.unlock()

	// unlocked: read each stream's head and compare against its window.
	mut keep_n := 0
	mut due := []string{}
	if sl := store.journal_stdlib_builtin('journal-streams', [jelem]) {
		if sl.is_element() {
			// held in a local array: the loop allocates (cx-platform-fabric#10)
			sl_items := sl.element().items
			for it in sl_items {
				sname := if it.is_scalar_node() {
					cx.scalar_value_str_public(it.scalar_node().value)
				} else {
					''
				}
				if sname == '' {
					continue
				}
				pol := fs_retention_for(&srv.cfg, sname) or { continue }
				if pol.hold || pol.hot <= 0 {
					continue // legal hold / unmanaged: never swept
				}
				mut head := i64(0)
				if hn := store.journal_stdlib_builtin('journal-head', [jelem, bus_str(sname)]) {
					if hn.is_element() && hn.element().name == 'entry' {
						head = hn.element().attr('seq').i64()
					}
				}
				if head > i64(pol.hot) {
					due << sname
					// the SMALLEST due window governs — a rotation seals every
					// stream at head−keep-n, and a stream under a LARGER window
					// must not be over-sealed by a smaller one's due-ness.
					if keep_n == 0 || pol.hot < keep_n {
						keep_n = pol.hot
					}
				}
			}
		}
	}
	if due.len == 0 {
		return
	}
	// a stream under legal hold anywhere on this mount blocks the whole
	// rotation: rotation moves EVERY stream, so it cannot honor a per-stream
	// hold without leaving that stream behind.
	for r in srv.cfg.retention {
		if r.hold {
			eprintln('cx fabric-serve: retention: tenant "${tenant}" has ${due.len} stream(s) over their hot window, but stream "${r.stream}" is under legal hold — rotation suspended (release the hold, or move the held stream to its own mount)')
			return
		}
	}
	srv.mu.@lock()
	mut m := srv.mounts[tenant] or {
		srv.mu.unlock()
		return
	}
	if m.rotating {
		srv.mu.unlock()
		return
	}
	m.rotating = true
	srv.rotate_q << FsRotateJob{
		tenant:  tenant
		conn_id: 0 // sweeper-driven: no requester to reply to
		stream:  0
		keep_n:  keep_n
	}
	srv.mu.unlock()
	eprintln('cx fabric-serve: retention: rotating tenant "${tenant}" (streams over window: ${due.join(', ')}; keep-n ${keep_n})')
	fs_drain_rotations(mut srv)
}

// fs_rotate_target derives the next-generation hot store URL. v1 supports
// the local substrates a fabric daemon owns outright (file:// + mem://);
// a cx-store:// journal mount refuses — rotating a SERVED store means
// creating a mount on the store daemon, which is that daemon's lifecycle,
// not this one's.
fn fs_rotate_target(url string, gen int) (string, string) {
	mut base := url
	// strip a previous generation suffix so rotations don't stack -gN-gM.
	if idx := base.last_index('-g') {
		suffix := base[idx + 2..]
		if suffix.len > 0 && suffix.bytes().all(it.is_digit()) {
			base = base[..idx]
		}
	}
	if base.starts_with('file://') || base.starts_with('mem://') {
		return '${base}-g${gen}', ''
	}
	return '', 'rotation of a ${base.all_before('://')}:// journal mount is not supported — the hot store must be a substrate this daemon owns (file:// or mem://); a served (cx-store://) journal store rotates on the store daemon side'
}

// fs_rotate_request_locked validates + queues one rotation (caller holds
// srv.mu). The reply is DEFERRED — it lands after the swap commits (or the
// refusal surfaces from the drain).
// fs_rotate_refusal — a rotate request's refusal, or none: the grant, keep-n=,
// the tenant's mount, a placement mount (§10.1: the store's groups own its
// streams), a rotation in flight, and the next generation's target
fn fs_rotate_refusal(srv &FabricServer, principal string, tenant string, keep_n int) ?cx.Node {
	if !fs_granted(&srv.cfg, principal, 'rotate', '*') {
		return mk_err(fab_err_denied, 'E_FABRIC_DENIED: "${principal}" holds no rotate grant')
	}
	if keep_n <= 0 {
		return mk_err(fab_err_wire, 'E_FABRIC_WIRE: rotate needs keep-n= (a positive per-stream hot-window size)')
	}
	mnt := srv.mounts[tenant] or {
		return mk_err(fab_err_tenant, 'E_FABRIC_TENANT: no mount for tenant "${tenant}"')
	}
	if mnt.placed {
		return mk_err(fab_err_rotate_blocked, 'E_FABRIC_ROTATE_BLOCKED: reason=placement — mount "${mnt.name}" is a placement mount; its streams live in the store\'s replication groups (§10.1)')
	}
	if mnt.rotating {
		return mk_err(fab_err_rotating, 'E_FABRIC_ROTATING: mount "${mnt.name}" is already rotating')
	}
	_, terr := fs_rotate_target(mnt.store_url, mnt.gen + 1)
	if terr != '' {
		return mk_err(fab_err_wire, 'E_FABRIC_WIRE: ${terr}')
	}
	return none
}

fn fs_rotate_request_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	keep_n := req.attr('keep-n').int()
	if refusal := fs_rotate_refusal(srv, c.principal, c.tenant, keep_n) {
		fs_error_locked(mut srv, c.id, stream, refusal)
		return
	}
	mut mnt := srv.mounts[c.tenant] or { return }
	mnt.rotating = true
	srv.rotate_q << FsRotateJob{
		tenant:  c.tenant
		conn_id: c.id
		stream:  stream
		keep_n:  keep_n
	}
}

// fs_drain_rotations runs queued rotations with srv.mu released around the
// heavy copy. Called after fs_drain_pumps at the connection loops' drain
// points.
fn fs_drain_rotations(mut srv FabricServer) {
	for {
		srv.mu.@lock()
		srv.drain_looks++
		if srv.rotate_q.len == 0 {
			srv.mu.unlock()
			return
		}
		jobs := srv.rotate_q.clone()
		srv.rotate_q.clear()
		srv.mu.unlock()
		for job in jobs {
			fs_rotate_run(mut srv, job)
		}
	}
}

// fs_rotate_fail clears the rotating flag and surfaces the refusal to the
// requester.
fn fs_rotate_fail(mut srv FabricServer, job FsRotateJob, errn cx.Node) {
	srv.mu.@lock()
	if mut mnt := srv.mounts[job.tenant] {
		mnt.rotating = false
	}
	if job.conn_id != 0 {
		fs_error_locked(mut srv, job.conn_id, job.stream, errn)
	}
	srv.mu.unlock()
	if job.conn_id == 0 {
		// #636 sweeper-driven: no requester to answer. A blocked rotation is
		// EXPECTED (a consumer is behind) — log and retry next tick; anything
		// else is a real fault and says so.
		ecode := err_code_of(errn)
		if ecode == fab_err_rotate_blocked {
			eprintln('cx fabric-serve: retention: rotation of "${job.tenant}" deferred — ${store.svc_err_text(errn)}')
		} else {
			eprintln('cx fabric-serve: retention: rotation of "${job.tenant}" FAILED — ${store.svc_err_text(errn)}')
		}
	}
}

fn fs_rotate_run(mut srv FabricServer, job FsRotateJob) {
	// ── locked: snapshot the mount ──
	srv.mu.@lock()
	mnt0 := srv.mounts[job.tenant] or {
		srv.mu.unlock()
		return
	}
	jelem := mnt0.journal_elem
	old_url := mnt0.store_url
	gen := mnt0.gen
	seed_hex := srv.cfg.identity_seed.hex()
	// LIVE group state joins the persisted offsets in the floor check below: a
	// group that has never acked holds NO offset alias, so the persisted scan
	// alone would not see it — and it is exactly the consumer a rotation would
	// strand (committed 0).
	mut live_groups := [][]string{}
	for _, s in srv.subs {
		if s.active && s.channel == '' && s.group != '' && s.tenant == job.tenant {
			live_groups << [s.stream, s.group, s.committed.str()]
		}
	}
	srv.mu.unlock()

	target, terr := fs_rotate_target(old_url, gen + 1)
	if terr != '' {
		fs_rotate_fail(mut srv, job, mk_err(fab_err_wire, 'E_FABRIC_WIRE: ${terr}'))
		return
	}
	// ── unlocked: the committed-floor guard — sealing a seq range some group
	// has not committed through would strand its uncommitted tail in the cold
	// segment; refuse with the offending group named. Persisted offsets are
	// the authority (a group with no live subscription still holds one).
	j, _, jok := store.jrn_get_open(jelem)
	if !jok {
		fs_rotate_fail(mut srv, job, mk_err(fab_err_wire, 'E_FABRIC_WIRE: rotate found no open journal'))
		return
	}
	// journal-streams answers a SEQUENCE OF NAMES (scalars), not elements.
	mut heads := map[string]i64{}
	if sl := store.journal_stdlib_builtin('journal-streams', [jelem]) {
		if sl.is_element() {
			// held in a local array: the loop allocates (cx-platform-fabric#10)
			sl_items := sl.element().items
			for it in sl_items {
				sname := if it.is_scalar_node() {
					cx.scalar_value_str_public(it.scalar_node().value)
				} else {
					''
				}
				if sname == '' {
					continue
				}
				if hn := store.journal_stdlib_builtin('journal-head', [jelem, bus_str(sname)]) {
					if hn.is_element() && hn.element().name == 'entry' {
						heads[sname] = hn.element().attr('seq').i64()
					}
				}
			}
		}
	}
	// every (stream, group) pair the mount knows: persisted offsets + live
	// subscriptions (the union — see the live_groups note above).
	mut pairs := [][]string{}
	lst := store.store_stdlib_builtin('store-list-aliases', [store.jrn_store_handle(j.store_id)]) or {
		bus_null()
	}
	if lst.is_element() {
		prefix := 'fabric/${job.tenant}/'
		// held in a local array: the loop allocates (cx-platform-fabric#10)
		lst_items := lst.element().items
		for it in lst_items {
			if it.is_element() && it.element().name == 'alias' {
				aname := it.element().attr('name')
				if !aname.starts_with(prefix) || !aname.ends_with('/offset') {
					continue
				}
				rest := aname[prefix.len..aname.len - '/offset'.len]
				parts := rest.split('/')
				if parts.len == 2 {
					pairs << [parts[0], parts[1], '']
				}
			}
		}
	}
	for lg in live_groups {
		mut seen := false
		for p in pairs {
			if p[0] == lg[0] && p[1] == lg[1] {
				seen = true
				break
			}
		}
		if !seen {
			pairs << [lg[0], lg[1], lg[2]]
		}
	}
	for p in pairs {
		sname := p[0]
		group := p[1]
		head := heads[sname] or { continue }
		mut boundary := head - job.keep_n
		if boundary < 0 {
			boundary = 0
		}
		if boundary == 0 {
			continue
		}
		// the persisted offset is the authority; a live-only group with no
		// persisted offset uses its in-memory committed mirror.
		mut committed := fab_load_committed(j, sname, group)
		if p[2] != '' && committed == 0 {
			committed = p[2].i64()
		}
		if committed < boundary {
			fs_rotate_fail(mut srv, job, mk_err(fab_err_rotate_blocked,
				'E_FABRIC_ROTATE_BLOCKED: group "${group}" on stream "${sname}" is committed through ${committed} < boundary ${boundary} — sealing would strand its uncommitted tail'))
			return
		}
	}
	// ── unlocked: the heavy copy ──
	r := store.journal_stdlib_builtin('journal-rotate', [jelem, cx.mk_map([
		session_kv('streams', bus_str('all')),
		session_kv('keep-n', bus_int(job.keep_n)),
		session_kv('target', bus_str(target)),
		session_kv('signing-key', bus_str(seed_hex)),
		session_kv('carry', bus_str('fabric/${job.tenant}/')),
	])]) or {
		fs_rotate_fail(mut srv, job, mk_err(fab_err_wire, 'E_FABRIC_WIRE: journal-rotate unavailable'))
		return
	}
	if is_err_value(r) {
		fs_rotate_fail(mut srv, job, r)
		return
	}
	re := r.element()
	mut new_j := cx.mk_element(cx.Element{})
	mut have_j := false
	for it in re.items {
		if it.is_element() && it.element().name == 'journal' {
			new_j = it
			have_j = true
		}
	}
	if !have_j {
		fs_rotate_fail(mut srv, job, mk_err(fab_err_wire, 'E_FABRIC_WIRE: rotation returned no journal'))
		return
	}
	new_fab := fabric_open([new_j])
	if is_err_value(new_fab) {
		fs_rotate_fail(mut srv, job, new_fab)
		return
	}
	// ── locked: the swap — the eviction moment ──
	srv.mu.@lock()
	mut mnt := srv.mounts[job.tenant] or {
		srv.mu.unlock()
		return
	}
	old_jelem := mnt.journal_elem
	mnt.journal_elem = new_j
	mnt.fab_elem = new_fab
	srv.subs_gen++ // an emit's turn holds the mount's fabric (FsConn.em_fab)
	mnt.store_url = target
	mnt.gen = gen + 1
	mnt.rotating = false
	mut reply_attrs := []cx.Attribute{}
	for a in re.attrs {
		reply_attrs << a
	}
	if job.conn_id != 0 {
		fs_reply_locked(mut srv, job.conn_id, job.stream, cx.mk_element(cx.Element{
			name:  'rotated'
			attrs: reply_attrs
		}))
	}
	// wake every durable subscription on the tenant — cursors stay valid
	// (committed ≥ boundary was enforced above; the hot window keeps
	// boundary..head).
	for sid, s in srv.subs {
		if s.active && s.channel == '' && s.tenant == job.tenant {
			fs_pump_request_locked(mut srv, sid)
		}
	}
	srv.mu.unlock()
	// close the OLD journal handle (owns_store → persists + releases the old
	// store: the sealed segment at rest) and deliver the queued pumps.
	store.journal_stdlib_builtin('journal-close', [old_jelem]) or { bus_null() }
	fs_drain_pumps(mut srv)
	// #636 archive disposition: the sealed predecessor is preserved under the
	// policy's archive store, or dropped when the policy says `none`. The
	// chain ANCHOR stays in the segment index either way — an archived
	// segment is rehydratable, a dropped one is still provably accounted for
	// (nothing is ever silently lost).
	fs_retention_dispose(mut srv, job.tenant, old_url, new_j)
}

// fs_retention_dispose applies the archive disposition to a just-sealed
// predecessor store. Uses the mount's governing policy (the `*` default when
// no stream-specific entry exists); an unmanaged mount keeps its predecessor
// in place, which is the conservative default.
fn fs_retention_dispose(mut srv FabricServer, tenant string, sealed_url string, hot_journal cx.Node) {
	pol := fs_retention_for(&srv.cfg, '*') or { return }
	if pol.hold {
		return // legal hold: never archive, never truncate
	}
	if pol.archive == '' {
		return // no disposition configured: leave the sealed store in place
	}
	if pol.archive == 'none' {
		// EPHEMERAL: drop the sealed store. Only a substrate the daemon owns
		// outright is dropped, and only after the swap — the live chain no
		// longer references it, and the anchor survives in the segment index.
		if sealed_url.starts_with('file://') {
			path := sealed_url['file://'.len..]
			os.rmdir_all(path) or {
				eprintln('cx fabric-serve: retention: could not drop sealed store ${store.store_url_redact_userinfo(sealed_url)}: ${err}')
				return
			}
			// Stream 20 (erasure_compliance §7): record the disposition on the
			// segment index so it stays TRUTHFUL — the erase walk follows it
			// (a dropped segment holds nothing to shred; an unrecorded drop
			// would read as an unreachable compliance surface).
			store.journal_stdlib_builtin('journal-segment-disposed', [hot_journal,
				bus_str(sealed_url), bus_str('none')]) or { bus_null() }
			eprintln('cx fabric-serve: retention: dropped sealed store ${store.store_url_redact_userinfo(sealed_url)} (archive="none"; the chain anchor is retained in the segment index)')
		}
		return
	}
	// ARCHIVE: copy the sealed store into the archive namespace under a
	// tenant/generation-qualified name, then drop the local copy. `store-clone`
	// is the porcelain that copies a whole store preserving content-hash IDs.
	if !sealed_url.starts_with('file://') {
		return
	}
	name := sealed_url.all_after_last('/')
	dest := '${pol.archive.trim_right('/')}/${tenant}/${name}'
	src := store.store_stdlib_builtin('store-open', [bus_str(sealed_url)]) or { return }
	if is_err_value(src) {
		eprintln('cx fabric-serve: retention: archive open failed for ${store.store_url_redact_userinfo(sealed_url)}: ${store.svc_err_text(src)}')
		return
	}
	dst := store.store_stdlib_builtin('store-open', [bus_str(dest)]) or { return }
	if is_err_value(dst) {
		eprintln('cx fabric-serve: retention: archive target open failed for ${store.store_url_redact_userinfo(dest)}: ${store.svc_err_text(dst)}')
		return
	}
	r := store.store_stdlib_builtin('store-clone', [src, dst]) or { return }
	if is_err_value(r) {
		eprintln('cx fabric-serve: retention: archive copy failed for ${store.store_url_redact_userinfo(sealed_url)}: ${store.svc_err_text(r)}')
		return
	}
	store.store_stdlib_builtin('store-close', [dst]) or { bus_null() }
	store.store_stdlib_builtin('store-close', [src]) or { bus_null() }
	// Stream 20 (erasure_compliance §7): record WHERE the archive copy lives
	// on the segment index — the erase walk reaches `archive=` stores through
	// it (the enumerated derived-artifact reach; an unrecorded copy would be
	// a silent compliance hole).
	store.journal_stdlib_builtin('journal-segment-disposed', [hot_journal, bus_str(sealed_url),
		bus_str(dest)]) or { bus_null() }
	eprintln('cx fabric-serve: retention: archived sealed store → ${store.store_url_redact_userinfo(dest)}')
}

// FsPumpRecord is one scanned journal entry from the unlocked render phase:
// the seq (cursor advance), the parsed entry (the locked policy gate needs
// it), and the pre-rendered event frame for a pattern match.
struct FsPumpRecord {
	seq     i64
	matched bool
	entry   cx.Element
	frame   []u8
}

// fs_pump delivers committed entries to ONE durable subscription — the
// lock-managed #642 pump. Semantics are fs_pump_locked's, phase-split:
// scan the journal from the cursor, push pattern-matching entries as
// `event` frames (stream-id = subscription id), advance the cursor past
// every scanned entry; a grouped subscription pushes only while it HOLDS
// the assignment and only up to the pending window's room; at the bound
// the pump stops — the next ack frees room and re-pumps (the log is the
// buffer).
fn fs_pump(mut srv FabricServer, sub_id int) {
	srv.mu.@lock()
	mut s := srv.subs[sub_id] or {
		srv.mu.unlock()
		return
	}
	if s.pumping {
		s.repump = true
		srv.mu.unlock()
		return
	}
	s.pumping = true
	mut parked := false
	for {
		s.repump = false
		// #15: the holds present at this snapshot are this pass's to answer
		for i in 0 .. s.holds.len {
			s.holds[i].armed = true
		}
		// ── locked: snapshot the delivery state ──
		if !s.active || s.channel != '' {
			break
		}
		if s.group != '' {
			key := fs_assign_key(s.tenant, s.stream, s.group)
			if (srv.assigns[key] or { -1 }) != s.id {
				break
			}
			if !fs_tenure_held_locked(srv, s.tenant, key) {
				break
			}
		}
		mount := srv.mounts[s.tenant] or { break }
		mut room := if s.group != '' {
			eff := if s.window > 0 { s.window } else { srv.cfg.pending_window }
			eff - s.inflight.len
		} else if s.window > 0 {
			int(s.credits)
		} else {
			2147483647
		}
		if room <= 0 {
			break
		}
		// cx-platform-fabric#37 slice E: a connection that cannot take one
		// more frame of this subscription's size stops the pump before it
		// reads (the writer resumes it), and a pass reads only what fits
		if s.frame_est > 0 && fs_pump_parks_locked(mut srv, s, s.frame_est) {
			parked = true
			break
		}
		rows := fs_pump_row_budget_locked(mut srv, s, room)
		cursor := s.cursor
		stream := s.stream
		pattern := s.pattern
		jelem := mount.journal_elem
		gated := s.max_deliveries > 0
		srv.mu.unlock()

		// ── UNLOCKED: journal read + pattern match + frame render (#642) ──
		records, more := fs_pump_rows(jelem, cursor, stream, pattern, sub_id, rows,
			!gated)

		srv.mu.@lock()
		s = srv.subs[sub_id] or {
			srv.mu.unlock()
			return
		}
		// ── locked: revalidate + apply ──
		if !s.active || s.channel != '' {
			break
		}
		if s.group != '' {
			key := fs_assign_key(s.tenant, s.stream, s.group)
			if (srv.assigns[key] or { -1 }) != s.id {
				break // assignment moved mid-render: apply nothing
			}
		}
		mut dead_lettered := false
		mut gate_fault := false
		mut pass_est := 0
		for rec in records {
			if rec.matched && rec.frame.len > pass_est {
				pass_est = rec.frame.len
			}
			if !rec.matched {
				s.cursor = rec.seq + 1 // every scanned entry is consumed
				continue
			}
			// room LIVE: acks can only have grown it mid-render (inflight
			// shrinks via ack; credits grow via credit frames) — recompute so
			// a mid-render replenishment is not wasted.
			room = if s.group != '' {
				eff := if s.window > 0 { s.window } else { srv.cfg.pending_window }
				eff - s.inflight.len
			} else if s.window > 0 {
				int(s.credits)
			} else {
				2147483647
			}
			if room <= 0 {
				// unsendable: the cursor stays BEFORE this record; an ack
				// re-pump resumes exactly here.
				s.repump = true
				break
			}
			// cx-platform-fabric#35: the connection's queue is at the byte
			// mark — the cursor stays BEFORE this record; the writer's drain
			// pumps it again
			if fs_pump_parks_locked(mut srv, s, rec.frame.len) {
				parked = true
				break
			}
			// §9.1 head-of-tail accounting — LOCKED (see the block comment).
			if s.max_deliveries > 0 && !s.counted && rec.seq > s.committed {
				if rec.entry.name == '' {
					// a placed group's policy arrived while this window was read
					// (§10.1): its rows were sent as texts, with no entry to gate —
					// the next round reads them as entries
					s.repump = true
					break
				}
				mut deliver := false
				mut att := i64(0)
				if mount.placed {
					// §10.1: the count and the policy ride the tenure record
					d, gok := fs_tenure_gate_locked(mut srv, s, rec.seq, rec.entry)
					if !gok {
						gate_fault = true
						break
					}
					deliver = d
					if d {
						att = fs_tenure_attempts_locked(mut srv, s, rec.seq)
					}
				} else {
					j, _, jok := store.jrn_get_open(mount.journal_elem)
					if !jok {
						gate_fault = true
						break
					}
					d, _, gok := fab_policy_gate(j, mount.journal_elem, s.stream, s.group,
						rec.seq, rec.entry, s.max_deliveries, s.dlq)
					if !gok {
						gate_fault = true
						break
					}
					deliver = d
					if d {
						_, a := fab_load_delivery(j, s.stream, s.group)
						att = a
					}
				}
				if !deliver {
					if rec.seq > s.committed {
						s.committed = rec.seq // dead-lettered + committed through
					}
					s.cursor = rec.seq + 1
					dead_lettered = true
					continue
				}
				s.counted = true
				s.charged = rec.seq
				// the served head carries its counted attempt as the embedded
				// tier's does (§9.1, cx-private#1684): the frame is re-rendered
				// with attempts= for this one entry.
				if b := fs_text_frame_bytes('event', i64(s.id), fab_entry_with_attempts(rec.entry,
					att))
				{
					fs_send_locked(mut srv, s.conn_id, b)
					if s.group != '' {
						s.inflight << rec.seq
					} else if s.window > 0 {
						s.credits--
					}
					s.cursor = rec.seq + 1
					continue
				}
			}
			if s.group != '' {
				s.inflight << rec.seq
			} else if s.window > 0 {
				s.credits--
			}
			s.cursor = rec.seq + 1
			fs_send_locked(mut srv, s.conn_id, rec.frame)
		}
		if pass_est > 0 {
			s.frame_est = pass_est // #37 slice E: the next pass's row budget
		}
		if parked {
			// the holds wait for the resumed pass's frames (a null now would
			// send the poller back for events the queue cannot yet take)
			break
		}
		// #15: the holds armed at this pass's snapshot follow its frames
		fs_send_holds_locked(mut srv, mut s, true)
		if dead_lettered {
			// a fired policy appended to the DLQ stream — queue its live
			// subscribers (drained by our fs_drain_pumps caller).
			for osid, o in srv.subs {
				if osid != s.id && o.active && o.channel == '' && o.tenant == s.tenant
					&& o.stream == s.dlq {
					fs_pump_request_locked(mut srv, osid)
				}
			}
		}
		if gate_fault {
			break // journal fault: stop this pass (fs_pump_locked returned here)
		}
		// another round if a request landed mid-pump, or the render was
		// truncated by the room cap / batch bound and entries remain.
		if !s.repump && !more {
			break
		}
	}
	// a pass that reached no apply (inactive, not the group's holder, tenure
	// not held, no room, no mount) answers every hold — except while a placed
	// group's tenure is not yet decided (#16): the tenure loop pumps the
	// group's subscriptions again when it decides, and that pass answers
	if !parked && !fs_tenure_undecided_locked(srv, s) {
		fs_send_holds_locked(mut srv, mut s, false)
	}
	s.pumping = false
	srv.mu.unlock()
}

// fs_tenure_undecided_locked: a group subscription on a PLACED mount whose
// tenure loop has not yet made its first look (cx-platform-fabric#16).
fn fs_tenure_undecided_locked(srv &FabricServer, s &FsSub) bool {
	if s.group == '' {
		return false
	}
	mount := srv.mounts[s.tenant] or { return false }
	if !mount.placed {
		return false
	}
	t := srv.tenures[fs_assign_key(s.tenant, s.stream, s.group)] or { return false }
	return !t.decided
}

// fs_tenure_decide_locked marks a tenure's first look done and pumps the
// group's local subscriptions holding a poll's reply
// (cx-platform-fabric#16).
fn fs_tenure_decide_locked(mut srv FabricServer, mut t FsTenure, tenant string, sname string, group string) {
	if t.decided {
		return
	}
	t.decided = true
	for sid, sb in srv.subs {
		if sb.active && sb.holds.len > 0 && sb.tenant == tenant && sb.stream == sname
			&& sb.group == group {
			fs_pump_request_locked(mut srv, sid)
		}
	}
}

// fs_send_holds_locked sends a subscription's held poll replies, null (all, or
// only the armed ones) — after the frames of the pass that answers them
// (cx-platform-fabric#15, RULED: POLL-1).
fn fs_send_holds_locked(mut srv FabricServer, mut s FsSub, armed_only bool) {
	if s.holds.len == 0 {
		return
	}
	mut keep := []FsHold{}
	for h in s.holds {
		if armed_only && !h.armed {
			keep << h
			continue
		}
		fs_reply_locked(mut srv, s.conn_id, h.stream, bus_null())
	}
	s.holds = keep
}

// fs_poll_locked answers `[poll sub=N]` (cx-platform-fabric#15, feature
// `poll`, RULED: POLL-1): the client's poll as a TURN. Frames of one
// connection are handled in order, so this connection's earlier subscribe,
// ack, credit, publish, publish-batch and emit are applied, and the pumps
// they queued have run, before this one: the reply (null, as ack and
// unsubscribe answer) is held on the
// subscription and sent right behind the frames of the next pump pass. A
// transient subscription's fan-out is queued in its emit's own turn: it is
// answered at once.
fn fs_poll_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	sid := fs_sub_id(req) or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_handle,
			'E_FABRIC_HANDLE: unknown subscription id ${req.attr('sub')}'))
		return
	}
	mut s := srv.subs[sid] or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_handle,
			'E_FABRIC_HANDLE: unknown subscription id ${sid}'))
		return
	}
	if s.conn_id != c.id {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: subscription ${sid} belongs to another connection'))
		return
	}
	if s.channel != '' {
		fs_reply_locked(mut srv, c.id, stream, bus_null())
		return
	}
	s.holds << FsHold{
		stream: stream
	}
	if s.pumping {
		s.repump = true
	}
	fs_pump_request_locked(mut srv, sid)
}

// g_fs_pump_read — journal entries the pump's reads have returned, all
// subscriptions together (fabric_pump_window_test.v reads it).
__global (
	g_fs_pump_read    i64
	g_fs_pump_renders i64 // event frames rendered from a node (fabric_pump_splice_test.v)
	g_fab_event_emits i64 // whole events written for bytes= alone (fabric_bytes_render_count_test.v)
)

// fs_pump_rows is the UNLOCKED phase: read entries above `cursor`, match
// the pattern, and pre-render up to `room` event frames. Returns the ordered
// records plus whether the scan stopped early (more entries may remain).
// Journal access serializes on the journal's own lock (jmu), never srv.mu.
//
// cx-platform-fabric#5: the read is one window, [cursor, cursor + span) with
// span = room up to fs_pump_window — never journal-since's whole tail, which
// a subscriber behind by a backlog read again for every window it drained
// (quadratic in the backlog; every reply in the store daemon's heap). A full
// window says more may remain; a short one reached the stream's head. An
// empty window reads journal-since once: the cursor may sit below the
// stream's retained floor, where only since skips to the first entry kept.
const fs_pump_window = 256

//
// https://github.com/cx-home/cx-platform-fabric/issues/33: with `splice` (a
// subscription with no §9.1 policy) a window is sent as the texts the
// journal holds (fs_splice_window) as far as they are the renderer's bytes; the
// rest of the window is read and rendered here.
fn fs_pump_render(jelem cx.Node, cursor i64, stream string, pattern BusPattern, sub_id int, room int) ([]FsPumpRecord, bool) {
	return fs_pump_rows(jelem, cursor, stream, pattern, sub_id, room, true)
}

fn fs_pump_rows(jelem cx.Node, cursor0 i64, stream string, pattern BusPattern, sub_id int, room0 int, splice bool) ([]FsPumpRecord, bool) {
	mut records := []FsPumpRecord{}
	mut cursor := cursor0
	mut room := room0
	span := if room < 1 { 1 } else if room < fs_pump_window { room } else { fs_pump_window }
	hi := cursor + i64(span) - 1
	mut windowed := true
	j, _, jok := store.jrn_get_open(jelem)
	if jok {
		if splice {
			records = fs_splice_window(jelem, j, stream, pattern, sub_id, cursor, fab_window_frames(j,
				stream, cursor, hi))
			if records.len > 0 {
				g_fs_pump_read += records.len
				cursor += i64(records.len)
				room -= records.len
				if cursor > hi {
					return records, true // a full window: entries may remain above it
				}
			}
		}
	}
	spliced := records.len > 0
	tp0 := time.sys_mono_now()
	mut r := store.journal_stdlib_builtin('journal-slice', [jelem, bus_int(cursor), bus_int(hi),
		bus_str(stream)]) or { return records, false }
	tp1 := time.sys_mono_now()
	if !r.is_element() || (r.element().name != 'err' && r.element().items.len == 0) {
		if spliced {
			return records, false // the window's texts reached the stream's head
		}
		windowed = false
		r = store.journal_stdlib_builtin('journal-since', [jelem, bus_int(cursor),
			bus_str(stream)]) or { return records, false }
	}
	if store.fab_trace_on() {
		eprintln('[fab-trace side=daemon step=pump-read sub=${sub_id} cursor=${cursor} windowed=${windowed} slice-us=${(tp1 - tp0) / 1000} since-us=${(time.sys_mono_now() - tp1) / 1000} wall-us=${fab_trace_wall_us()}]')
	}
	if !r.is_element() {
		return records, false
	}
	re := r.element()
	if re.name == 'err' {
		return records, false
	}
	g_fs_pump_read += re.items.len
	frames, flo := if jok { fab_frames_of(j, stream, re.items) } else { []store.JrnRunFrame{}, i64(0) }
	mut framed := 0
	mut last := i64(0)
	for it in re.items {
		if it.is_element() && it.element().name == 'entry' {
			if framed >= room {
				return records, true // room-capped: entries remain behind
			}
			if !windowed && records.len >= fs_pump_window {
				return records, true // the since fallback, read a window at a time too
			}
			mut seq := i64(0)
			for a in it.element().attrs {
				if a.name == 'seq' {
					seq = cx.scalar_value_str_public(a.value).i64()
				}
			}
			mut event := bus_null()
			mut has_event := false
			for ch in it.element().items {
				if ch.is_element() {
					if ch.element().name == 'event' && ch.element().items.len > 0 {
						event = ch.element().items[0]
						has_event = true
					}
				}
			}
			last = seq
			if has_event && fs_pattern_matches(pattern, event) {
				// bytes= and the frame with the event written whole at most once (fabric#36)
				sent, b := fs_entry_frame(it.element(), seq, event, frames, flo, sub_id, if jok { j.store_id } else { -1 }) or {
					continue
				}
				records << FsPumpRecord{
					seq:     seq
					matched: true
					entry:   *sent.element()
					frame:   b
				}
				framed++
			} else {
				records << FsPumpRecord{
					seq:     seq
					matched: false
				}
			}
		}
	}
	// a full window: entries may remain above it
	return records, windowed && last >= hi
}


// ── health/ready listener (store-serve posture: unauthenticated, minimal) ─

// fabric_serve_health_loop answers GET /health and GET /ready with the shared
// ServiceState bodies — probe-compatible with `cx store-health --url` (it
// checks for `[accepting true]`). Anything else is 404. One request per
// connection; this is a probe endpoint, not a data plane.
pub fn fabric_serve_health_loop(mut srv FabricServer, server cx.Node) {
	for {
		mut lh := net_mut_handle(server) or { break }
		conn := cxnet.net_accept_real(mut lh)
		if is_err_value(conn) {
			break
		}
		net_id := net_handle_id(conn) or { continue }
		mut h := net_mut_handle(conn) or {
			net_close_id(net_id)
			continue
		}
		h.read_deadline_ms = 2000
		req_line := net_read_line_buf(mut h) or {
			net_close_id(net_id)
			continue
		}
		// drain headers to the blank line so the peer's write completes.
		for {
			l := net_read_line_buf(mut h) or { break }
			if l == '' {
				break
			}
		}
		parts := req_line.split(' ')
		mut status := '404 Not Found'
		mut body := '[err code="cx-err:CXER4926" message="E_FABRIC_WIRE: unknown probe path"]'
		if parts.len >= 2 && parts[0] == 'GET' {
			if parts[1] == '/health' {
				status = '200 OK'
				body = store.svc_health_response()
			} else if parts[1] == '/ready' {
				status = '200 OK'
				mut st := srv.state
				body = st.ready_response()
			}
		}
		resp := 'HTTP/1.1 ${status}\r\nContent-Type: application/cx; charset=utf-8\r\nContent-Length: ${body.len}\r\nConnection: close\r\n\r\n${body}'
		net_h_write(mut h, resp.bytes()) or {}
		net_close_id(net_id)
	}
}

// fs_sub_id reads a verb's `sub=` as a subscription id: ASCII decimal digits
// only, within the id space the daemon issues (a positive i32). Anything else
// — `7x`, `8.0`, `+7`, ` 7`, `0x7`, empty — names no subscription and the verb
// refuses E_FABRIC_HANDLE (fabric.md §13.1: "an id that is not a subscription
// refuses E_FABRIC_HANDLE"). V's lenient `.int()` read the leading digits, so
// `sub="7x"` from the owning connection released sub 7 (the XAP2b reader's
// W6a/W6c, RULED: STREAM-1).
fn fs_sub_id(req cx.Element) ?int {
	s := req.attr('sub')
	if s.len == 0 || s.len > 10 {
		return none
	}
	for ch in s {
		if ch < `0` || ch > `9` {
			return none
		}
	}
	v := s.u64()
	if v > u64(max_i32) {
		return none
	}
	return int(v)
}

// fs_declare_locked runs §9.3's declare on the mount: a declare appends the [schema-version …]
// marker, so it needs the publish grant on the stream; the marker is the session principal's.
fn fs_declare_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	sname := req.attr('stream')
	if sname == '' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire, 'E_FABRIC_WIRE: declare needs stream='))
		return
	}
	if !fs_granted(&srv.cfg, c.principal, 'publish', sname) {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: "${c.principal}" holds no publish grant on stream "${sname}"'))
		return
	}
	mount := srv.mounts[c.tenant] or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_tenant,
			'E_FABRIC_TENANT: no fabric mounted for tenant "${c.tenant}"'))
		return
	}
	mut schema := cx.mk_null()
	mut opts := [cx.mk_entry('actor', bus_str(c.principal))]
	for it in req.items {
		if !it.is_element() || it.element().items.len == 0 {
			continue
		}
		match it.element().name {
			'schema' { schema = it.element().items[0] }
			'claim' { opts << cx.mk_entry('claim', it.element().items[0]) }
			else {}
		}
	}
	if schema.is_null() {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire, 'E_FABRIC_WIRE: declare needs a [schema …] child'))
		return
	}
	r := fabric_declare([mount.fab_elem, bus_str(sname), schema, cx.mk_map(opts)])
	if is_err_value(r) {
		fs_error_locked(mut srv, c.id, stream, r)
		return
	}
	fs_reply_locked(mut srv, c.id, stream, r)
}

// fs_declared_locked answers §9.3's declared for a stream the principal may observe.
fn fs_declared_locked(mut srv FabricServer, mut c FsConn, stream i64, req cx.Element) {
	sname := req.attr('stream')
	if sname == '' {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_wire, 'E_FABRIC_WIRE: declared needs stream='))
		return
	}
	if !fs_granted(&srv.cfg, c.principal, 'observe', sname) && !fs_granted(&srv.cfg, c.principal, 'consume', sname) {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_denied,
			'E_FABRIC_DENIED: "${c.principal}" holds no observe grant on stream "${sname}"'))
		return
	}
	mount := srv.mounts[c.tenant] or {
		fs_error_locked(mut srv, c.id, stream, mk_err(fab_err_tenant,
			'E_FABRIC_TENANT: no fabric mounted for tenant "${c.tenant}"'))
		return
	}
	fs_reply_locked(mut srv, c.id, stream, fabric_declared([mount.fab_elem, bus_str(sname)]))
}

// ── §10.1 group tenures (cx-platform-fabric#5) ─────────────────────────────
//
// One record stream per (stream, group) on a placement mount,
// `fabric:tenure:<byte length of stream>:<stream>:<group>`; every entry is
// `[tenure node= epoch= offset= lease-ms=]` or `[tenure-release node= epoch=
// offset=]`, appended at expect-pos = the head this node saw (a compare-and-
// set), so the head names the holder and the committed offset. A group with a
// §9.1 redelivery policy has it on the record too — `max-deliveries= dlq=`,
// and `d-seq= d-attempts=` while its head entry is counted — and every record
// a node appends carries them forward (the stream keeps only its newest
// entry), so the policy and the count move with the tenure. A thread per
// tenure this node's group subscribers want reads the head on a handle of its
// own (linearizable), renews while it holds, takes it when it is free,
// released, or unmoved for lease-ms × (1 + ρ) on this node's monotonic
// clock, stops delivering when its last successful append was sent more than
// lease-ms × (1 − ρ) / (1 + ρ) ago, and releases it when the last local
// subscriber leaves or the node shuts down.

const fs_tenure_lease_ms = i64(3000)
const fs_tenure_rho = 0.01

@[heap]
struct FsTenure {
mut:
	mu         &sync.Mutex = unsafe { nil } // this node's appends to the tenure stream, one at a time
	held       bool // written under srv.mu (the pump reads it there)
	// cx-platform-fabric#16: the tenure loop's FIRST look is done (under
	// srv.mu), whatever it found — this node took it, another node holds it,
	// or the journal did not open. Until then a group subscription's pump
	// keeps its held poll replies: the pass that runs once the tenure is
	// decided answers them, behind the backlog when this node took it.
	decided bool
	epoch      i64
	offset     i64
	head       i64
	holder     string
	released   bool
	moved_ms   i64
	renewed_ms i64
	// §9.1 on a placement mount (t.mu): what the head record says — the
	// group's policy and the delivery count of its head entry — set by
	// fs_tenure_read_head and by this node's own successful appends
	pol_max i64
	pol_dlq string
	d_seq   i64
	d_att   i64
	// the policy this node's subscribers declared (set at subscribe): written
	// on this node's records while the head carries none
	want_max i64
	want_dlq string
	// cx-platform-fabric#28: the holder's wake (fs_tenure_hold_idle): a
	// subscription coming or going writes an octet to wake_wr
	// (fs_subs_moved_locked); -1 when the pipe could not be made
	wake_rd int = -1
	wake_wr int = -1
	// the head record's attributes this binary does not know (t.mu), carried
	// forward as they were on every record this node appends: the stream keeps
	// only its newest entry, and in a rolling upgrade a newer binary's
	// attribute must survive an older node's renewal, commit or release
	extra []cx.Attribute
}

// the attributes of a tenure record this binary writes itself
const fs_tenure_known_attrs = ['node', 'epoch', 'offset', 'lease-ms', 'max-deliveries', 'dlq', 'd-seq',
	'd-attempts']

fn fs_mono_ms() i64 {
	return i64(time.sys_mono_now() / 1000000)
}

fn fs_tenure_stream(stream string, group string) string {
	return 'fabric:tenure:${stream.len}:${stream}:${group}'
}

fn fs_tenure_held_locked(srv &FabricServer, tenant string, key string) bool {
	mount := srv.mounts[tenant] or { return false }
	if !mount.placed {
		return true
	}
	t := srv.tenures[key] or { return false }
	return t.held
}

fn fs_tenure_ensure_locked(mut srv FabricServer, tenant string, sname string, group string) {
	mount := srv.mounts[tenant] or { return }
	if !mount.placed {
		return
	}
	key := fs_assign_key(tenant, sname, group)
	if key in srv.tenures {
		return
	}
	srv.tenures[key] = fs_tenure_new()
	mut opts := mount.jopts.clone()
	opts << session_kv('group-read', bus_str('linearizable'))
	jopen := [mount.jopen[0], mount.jopen[1], cx.mk_map(opts)]
	spawn fs_tenure_loop(mut srv, tenant, sname, group, jopen)
}

// fs_tenure_policy_known — the group's §9.1 policy as this node knows it: the
// head record's, else the one this node's subscribers declared; (0, '') none
fn fs_tenure_policy_known(t &FsTenure) (i64, string) {
	if t.pol_max > 0 {
		return t.pol_max, t.pol_dlq
	}
	return t.want_max, t.want_dlq
}

// fs_tenure_policy_resolve reconciles a subscription's declared policy with
// the tenure's (§9.1, as fab_policy_resolve does against the store's alias):
// declaring none inherits, the same one again is taken, another refuses.
// Returns the effective (max, dlq). t.mu held by the caller.
fn fs_tenure_policy_resolve(t &FsTenure, group string, decl_max i64, decl_dlq string) (i64, string, cx.Node, bool) {
	have_max, have_dlq := fs_tenure_policy_known(t)
	if decl_max == 0 {
		return have_max, have_dlq, bus_null(), true
	}
	if have_max == 0 || (have_max == decl_max && have_dlq == decl_dlq) {
		return decl_max, decl_dlq, bus_null(), true
	}
	return 0, '', mk_err(fab_err_policy, 'E_FABRIC_POLICY: group "${group}" already carries {max-deliveries: ${have_max}, dlq: "${have_dlq}"} — a conflicting redeclaration ({max-deliveries: ${decl_max}, dlq: "${decl_dlq}"}) refuses (group siblings never run divergent policies silently)'), false
}

// fs_tenure_subs_policy_locked — the group's subscriptions on this node run
// the tenure's policy, whatever each declared (srv.mu held)
fn fs_tenure_subs_policy_locked(mut srv FabricServer, tenant string, sname string, group string, max i64, dlq string) {
	for _, mut sb in srv.subs {
		if sb.tenant == tenant && sb.stream == sname && sb.group == group && sb.channel == '' {
			sb.max_deliveries = max
			sb.dlq = dlq
		}
	}
}

// fs_tenure_want_locked records the policy a subscription of this node
// declared as the one this node writes while the head carries none, and gives
// the group's subscriptions here the policy known now (srv.mu held; t.mu
// taken inside). The conflict was refused before the subscription was made.
fn fs_tenure_want_locked(mut srv FabricServer, tenant string, sname string, group string, decl_max i64, decl_dlq string) {
	mut t := srv.tenures[fs_assign_key(tenant, sname, group)] or { return }
	t.mu.@lock()
	if decl_max > 0 && t.pol_max == 0 && t.want_max == 0 {
		t.want_max = decl_max
		t.want_dlq = decl_dlq
	}
	max, dlq := fs_tenure_policy_known(t)
	t.mu.unlock()
	fs_tenure_subs_policy_locked(mut srv, tenant, sname, group, max, dlq)
}

// fs_tenure_count_next — the §9.1 count of the group's head entry `seq` when
// it is delivered anew, given the count the tenure record carries (d_seq,
// d_att): one more for the same entry, one for another; and whether that
// passes `max` (the entry is dead-lettered instead of delivered).
fn fs_tenure_count_next(d_seq i64, d_att i64, seq i64, max i64) (i64, bool) {
	next := if d_seq == seq { d_att + 1 } else { i64(1) }
	return next, next > max
}

// fs_tenure_record — this node's record: [tenure …] or [tenure-release …],
// with the group's policy and the count the tenure carries
fn fs_tenure_record(srv &FabricServer, t &FsTenure, release bool, epoch i64, offset i64) cx.Node {
	return fs_tenure_record_with(srv, t, release, epoch, offset, t.d_seq, t.d_att)
}

// fs_tenure_record_with — this node's record with the count (d_seq, d_att):
// `max-deliveries= dlq=` when the group has a policy (the head's, else the
// one this node's subscribers declared), and `d-seq= d-attempts=` when that
// policy counts an entry above `offset` (a count at or below the committed
// offset is over: the ack came, or the entry was dead-lettered)
fn fs_tenure_record_with(srv &FabricServer, t &FsTenure, release bool, epoch i64, offset i64, d_seq i64, d_att i64) cx.Node {
	mut attrs := [
		bus_attr('node', srv.node_id),
		bus_attr_int('epoch', int(epoch)),
		bus_attr_int('offset', int(offset)),
	]
	if !release {
		attrs << bus_attr_int('lease-ms', int(fs_tenure_lease_ms))
	}
	max, dlq := fs_tenure_policy_known(t)
	if max > 0 && dlq != '' {
		attrs << bus_attr_int('max-deliveries', max)
		attrs << bus_attr('dlq', dlq)
		if d_att > 0 && d_seq > offset {
			attrs << bus_attr_int('d-seq', d_seq)
			attrs << bus_attr_int('d-attempts', d_att)
		}
	}
	for x in t.extra {
		attrs << x
	}
	return cx.mk_element(cx.Element{
		name:  if release { 'tenure-release' } else { 'tenure' }
		attrs: attrs
	})
}

// fs_tenure_note_policy — the policy and the count a record carries, as the
// tenure's (absent attributes are none: every record carries them forward)
fn fs_tenure_note_policy(mut t FsTenure, rec cx.Element) {
	t.pol_max = rec.attr('max-deliveries').i64()
	t.pol_dlq = rec.attr('dlq')
	t.d_seq = rec.attr('d-seq').i64()
	t.d_att = rec.attr('d-attempts').i64()
	if t.pol_max <= 0 || t.pol_dlq == '' {
		t.pol_max = 0
		t.pol_dlq = ''
	}
	if t.pol_max == 0 || t.d_seq <= 0 || t.d_att <= 0 {
		t.d_seq = 0
		t.d_att = 0
	}
	t.extra = rec.attrs.filter(it.name !in fs_tenure_known_attrs)
}

// fs_tenure_note_record — the head record as the tenure's state: the holder,
// whether it released, the committed offset, the epoch of a take, the policy
// and the count
fn fs_tenure_note_record(mut t FsTenure, rec cx.Element) {
	t.released = rec.name == 'tenure-release'
	t.holder = rec.attr('node')
	t.offset = rec.attr('offset').i64()
	if rec.name == 'tenure' && t.holder != '' {
		t.epoch = rec.attr('epoch').i64()
	}
	fs_tenure_note_policy(mut t, rec)
}

// fs_tenure_append appends this node's record at expect-pos = t.head (t.mu
// held by the caller); the new head's seq, or 0 with the err node. A record
// that went in is the head: its policy and count are the tenure's.
fn fs_tenure_append(srv &FabricServer, jn cx.Node, tstream string, mut t FsTenure, rec cx.Node) (i64, cx.Node) {
	mut kv := [
		session_kv('actor', bus_str(srv.cfg.identity_did)),
		session_kv('authority', bus_str('fabric:tenure')),
		session_kv('stream', bus_str(tstream)),
		session_kv('expect-pos', bus_int(t.head)),
	]
	// §10.1: the take that creates the tenure stream makes it keep only its
	// newest entry (journal.md §3.2), so it holds one record however long
	// the group lives
	if t.head == 0 {
		kv << session_kv('keep', bus_str('newest'))
	}
	att := cx.mk_map(kv)
	sent := fs_mono_ms()
	r := store.journal_stdlib_builtin('journal-append', [jn, rec, att]) or {
		return 0, mk_err(fab_err_group, 'E_FABRIC_GROUP: tenure append unavailable')
	}
	if is_err_value(r) || !r.is_element() || r.element().name != 'entry' {
		return 0, r
	}
	mut q := i64(0)
	for a in r.element().attrs {
		if a.name == 'seq' {
			q = cx.scalar_value_str_public(a.value).i64()
		}
	}
	t.head = q
	t.moved_ms = fs_mono_ms()
	t.renewed_ms = sent
	if rec.is_element() {
		fs_tenure_note_policy(mut t, *rec.element()) // the head now says what this record does
	}
	return q, bus_null()
}

// fs_tenure_commit_locked — an ack's commit on a placement mount: the
// holder's record with the new offset (srv.mu held; t.mu taken inside)
fn fs_tenure_commit_locked(mut srv FabricServer, tenant string, sname string, group string, seq i64, charge i64, max i64) cx.Node {
	key := fs_assign_key(tenant, sname, group)
	mount := srv.mounts[tenant] or { return mk_err(fab_err_tenant, 'E_FABRIC_TENANT: no mount') }
	mut t := srv.tenures[key] or {
		return mk_err(fab_err_group, 'E_FABRIC_GROUP: this node holds no tenure of group "${group}" on "${sname}" (§10.1)')
	}
	if !t.held {
		return mk_err(fab_err_group, 'E_FABRIC_GROUP: this node does not hold the tenure of group "${group}" on "${sname}" (§10.1)')
	}
	t.mu.@lock()
	// cx-platform-connector#50: an entry in flight above the new offset is
	// charged in the same record (d-seq / d-attempts), never dead-lettered here
	rec := if charge > 0 {
		next, _ := fs_tenure_count_next(t.d_seq, t.d_att, charge, max)
		fs_tenure_record_with(srv, t, false, t.epoch, seq, charge, next)
	} else {
		fs_tenure_record(srv, t, false, t.epoch, seq)
	}
	q, errn := fs_tenure_append(srv, mount.journal_elem, fs_tenure_stream(sname, group), mut t,
		rec)
	if q > 0 {
		t.offset = seq
	}
	t.mu.unlock()
	if q == 0 {
		if render_canonical(errn).contains('CXER1114') {
			t.held = false // deposed: another node took the tenure
		}
		return mk_err(fab_err_group, 'E_FABRIC_GROUP: the commit of offset ${seq} for group "${group}" on "${sname}" was refused — the tenure moved (§10.1): ${render_canonical(errn)}')
	}
	return bus_null()
}

// fs_tenure_drop_delivery_locked — a node that lost the tenure drops its
// delivery state for the group: nothing in flight, the cursor back at the
// committed offset + 1 (srv.mu held)
fn fs_tenure_drop_delivery_locked(mut srv FabricServer, tenant string, sname string, group string) {
	for _, mut sb in srv.subs {
		if sb.tenant == tenant && sb.stream == sname && sb.group == group {
			sb.inflight = []i64{}
			sb.cursor = sb.committed + 1
		}
	}
}

// fs_tenure_gate_locked — the §9.1 head-of-tail accounting on a placement
// mount, where the count rides the tenure record (fab_policy_gate's work
// against the store's aliases elsewhere). `seq` is the group's head entry,
// about to be delivered anew by the tenure's holder. Returns (deliver, ok):
//   deliver=true  — the holder's record went in with `d-seq=seq d-attempts=`
//                   the next count; the caller delivers the entry carrying it;
//   deliver=false — the count would pass max-deliveries: the entry went to the
//                   DLQ stream as `[dead-letter …]` and the holder's record
//                   went in with `offset=seq` and no count (the caller moves
//                   its committed mirror and does not deliver). A node that
//                   dies between those two appends leaves the entry counted
//                   out and uncommitted, so the next holder dead-letters it
//                   again: at-least-once on the DLQ stream;
//   ok=false      — an append was refused or failed: nothing is delivered. A
//                   `CXER1114` refusal of the record is a deposed holder,
//                   which drops its delivery state for the group.
// srv.mu held; t.mu taken inside, as fs_tenure_commit_locked does.
fn fs_tenure_gate_locked(mut srv FabricServer, s &FsSub, seq i64, entry cx.Element) (bool, bool) {
	mount := srv.mounts[s.tenant] or { return false, false }
	mut t := srv.tenures[fs_assign_key(s.tenant, s.stream, s.group)] or { return false, false }
	if !t.held {
		return false, false
	}
	tstream := fs_tenure_stream(s.stream, s.group)
	t.mu.@lock()
	next, dead := fs_tenure_count_next(t.d_seq, t.d_att, seq, s.max_deliveries)
	mut q := i64(0)
	mut errn := bus_null()
	if dead {
		dl := fab_dead_letter(s.stream, s.group, seq, t.d_att, entry)
		r := store.journal_stdlib_builtin('journal-append', [mount.journal_elem, dl,
			fab_dead_letter_attribution(s.group, s.dlq)]) or {
			mk_err(fab_err_policy, 'E_FABRIC_POLICY: journal-append unavailable for dead-letter')
		}
		if is_err_value(r) && !fab_append_held(r) {
			t.mu.unlock()
			return false, false // the journal's refusal: the entry stays the head
		}
		q, errn = fs_tenure_append(srv, mount.journal_elem, tstream, mut t, fs_tenure_record_with(srv,
			t, false, t.epoch, seq, 0, 0))
		if q > 0 {
			t.offset = seq
		}
	} else {
		q, errn = fs_tenure_append(srv, mount.journal_elem, tstream, mut t, fs_tenure_record_with(srv,
			t, false, t.epoch, t.offset, seq, next))
	}
	t.mu.unlock()
	if q == 0 {
		if render_canonical(errn).contains('CXER1114') {
			t.held = false // deposed: another node took the tenure
			fs_tenure_drop_delivery_locked(mut srv, s.tenant, s.stream, s.group)
		}
		return false, false
	}
	return !dead, true
}

// fs_tenure_attempts_locked — the count the tenure carries for `seq`, the
// entry fs_tenure_gate_locked just counted (srv.mu held; t.mu taken inside)
fn fs_tenure_attempts_locked(mut srv FabricServer, s &FsSub, seq i64) i64 {
	mut t := srv.tenures[fs_assign_key(s.tenant, s.stream, s.group)] or { return 1 }
	t.mu.@lock()
	att := if t.d_seq == seq && t.d_att > 0 { t.d_att } else { i64(1) }
	t.mu.unlock()
	return att
}

fn fs_tenure_local_live_locked(srv &FabricServer, tenant string, sname string, group string) bool {
	for _, s in srv.subs {
		if s.active && s.tenant == tenant && s.stream == sname && s.group == group {
			return true
		}
	}
	return false
}

// fs_tenure_read_head reads the tenure stream past the head this node knows
// (a linearizable since on the tenure handle: the leaseholder's state) and
// takes its last entry as the head (t.mu held)
fn fs_tenure_read_head(jn cx.Node, tstream string, mut t FsTenure) bool {
	r := store.journal_stdlib_builtin('journal-since', [jn, bus_int(t.head + 1), bus_str(tstream)]) or {
		return false
	}
	if is_err_value(r) || !r.is_element() {
		return false
	}
	fs_tenure_note_answer(r, mut t)
	return true
}

// fs_tenure_note_answer takes the newest entry past the head this node knows
// from a `since` answer on the tenure stream as the head — its seq, when it
// moved (this node's clock), the holder, whether it is a release, the
// committed offset — and answers whether there was one (t.mu held). An entry
// a voter served is committed, so a node may act on it: its own append is a
// compare-and-set at that head, refused if the head has moved since.
fn fs_tenure_note_answer(r cx.Node, mut t FsTenure) bool {
	if is_err_value(r) || !r.is_element() {
		return false
	}
	mut last := ?cx.Element(none)
	mut q := t.head
	for it in r.element().items {
		if it.is_element() && it.element().name == 'entry' {
			for a in it.element().attrs {
				if a.name == 'seq' {
					v := cx.scalar_value_str_public(a.value).i64()
					if v > q {
						q = v
						last = *it.element()
					}
				}
			}
		}
	}
	h := last or { return false }
	t.head = q
	t.moved_ms = fs_mono_ms()
	for ch in h.items {
		if ch.is_element() && ch.element().name == 'event' && ch.element().items.len > 0
			&& ch.element().items[0].is_element() {
			fs_tenure_note_record(mut t, *ch.element().items[0].element())
		}
	}
	return true
}

fn fs_tenure_loop(mut srv FabricServer, tenant string, sname string, group string, jopen []cx.Node) {
	key := fs_assign_key(tenant, sname, group)
	tstream := fs_tenure_stream(sname, group)
	mut t := srv.tenures[key] or { return }
	mut jn := bus_null()
	mut opened := false
	expire := i64(f64(fs_tenure_lease_ms) * (1.0 - fs_tenure_rho) / (1.0 + fs_tenure_rho))
	take_after := i64(f64(fs_tenure_lease_ms) * (1.0 + fs_tenure_rho))
	// the wait on the tenure stream ended on an entry and noted it as the
	// head: the next look acts on it without reading the head again
	mut fresh := false
	// #28: the mount's journal handle has read the stream once (fs_tenure_warm)
	mut warmed := false
	for {
		stopping := fs_stopping()
		srv.mu.@lock()
		live := !stopping && fs_tenure_local_live_locked(srv, tenant, sname, group)
		if !live {
			was := t.held
			t.held = false
			// cx-platform-fabric#31: a loop that has its journal handle open
			// lingers after the release (fs_tenure_linger) instead of leaving
			// at once, so its key stays in srv.tenures for that time
			linger := !stopping && opened && fs_tenure_linger_ms > 0
			if !linger {
				srv.tenures.delete(key)
			}
			srv.mu.unlock()
			if was && opened {
				// a sibling takes it at once instead of after the lease
				t.mu.@lock()
				tr0 := time.sys_mono_now()
				if store.fab_trace_on() {
					eprintln('[fab-trace side=daemon step=tenure-release-begin group=${group} stopping=${stopping} wall-us=${fab_trace_wall_us()}]')
				}
				rq, _ := fs_tenure_append(srv, jn, tstream, mut t, fs_tenure_record(srv, t,
					true, t.epoch, t.offset))
				if rq > 0 {
					// the head is this node's release: a later look here takes
					// it (a new epoch), never renews the hold it gave up
					t.released = true
				}
				if store.fab_trace_on() {
					eprintln('[fab-trace side=daemon step=tenure-release group=${group} seq=${rq} append-us=${(time.sys_mono_now() - tr0) / 1000} wall-us=${fab_trace_wall_us()}]')
				}
				t.mu.unlock()
			}
			if linger {
				back := fs_tenure_linger(mut srv, tenant, sname, group, fs_tenure_linger_ms)
				srv.mu.@lock()
				// a subscriber that came as the linger ran out is served by
				// this loop too: the key is still here, so no other loop
				// was started for it
				again := back || (!fs_stopping()
					&& fs_tenure_local_live_locked(srv, tenant, sname, group))
				if !again {
					srv.tenures.delete(key)
				}
				srv.mu.unlock()
				if store.fab_trace_on() {
					eprintln('[fab-trace side=daemon step=tenure-linger group=${group} back=${again} wall-us=${fab_trace_wall_us()}]')
				}
				if again {
					continue
				}
			}
			if opened {
				_ := store.journal_stdlib_builtin('journal-close', [jn]) or { bus_null() }
			}
			fs_tenure_close_wake(mut t)
			return
		}
		srv.mu.unlock()
		if !opened {
			to0 := time.sys_mono_now()
			jn = store.journal_stdlib_builtin('journal-open', jopen) or { bus_null() }
			if store.fab_trace_on() {
				eprintln('[fab-trace side=daemon step=tenure-open group=${group} open-us=${(time.sys_mono_now() - to0) / 1000} wall-us=${fab_trace_wall_us()}]')
			}
			if is_err_value(jn) || !jn.is_element() {
				// #16: a tenure that cannot be read is decided — not held
				srv.mu.@lock()
				fs_tenure_decide_locked(mut srv, mut t, tenant, sname, group)
				srv.mu.unlock()
				fs_drain_pumps(mut srv)
				time.sleep(500 * time.millisecond)
				continue
			}
			opened = true
		}
		t.mu.@lock()
		now := fs_mono_ms()
		mut took := false
		mut deposed := false
		mut lapsed := false
		th0 := time.sys_mono_now()
		was_fresh := fresh
		looked := fresh || fs_tenure_read_head(jn, tstream, mut t)
		if store.fab_trace_on() && !was_fresh {
			eprintln('[fab-trace side=daemon step=tenure-head group=${group} read-us=${(time.sys_mono_now() - th0) / 1000} ok=${looked} head=${t.head} released=${t.released} wall-us=${fab_trace_wall_us()}]')
		}
		if looked {
			if t.pol_max > 0 && t.want_max > 0
				&& (t.want_max != t.pol_max || t.want_dlq != t.pol_dlq) {
				// §9.1 on a placement mount: the tenure record's policy is the
				// group's — a subscription here declared another before this
				// node had read the head
				eprintln('cx fabric-serve: group "${group}" on "${sname}" carries {max-deliveries: ${t.pol_max}, dlq: "${t.pol_dlq}"} on its tenure record (§10.1) — a subscription of this node declared {max-deliveries: ${t.want_max}, dlq: "${t.want_dlq}"}; the tenure record\'s policy is used')
				t.want_max = t.pol_max
				t.want_dlq = t.pol_dlq
			}
			mine := t.holder == srv.node_id && !t.released
			if t.held && !mine {
				deposed = true
			} else if mine && now - t.renewed_ms >= fs_tenure_lease_ms / 3 {
				tr0 := time.sys_mono_now()
				q, _ := fs_tenure_append(srv, jn, tstream, mut t, fs_tenure_record(srv, t,
					false, t.epoch, t.offset))
				if store.fab_trace_on() {
					eprintln('[fab-trace side=daemon step=tenure-renew group=${group} seq=${q} append-us=${(time.sys_mono_now() - tr0) / 1000} wall-us=${fab_trace_wall_us()}]')
				}
				if q > 0 && !t.held {
					took = true // a renewal after a lapse: no one took it meanwhile
				}
			} else if !mine && (t.head == 0 || t.released || t.holder == ''
				|| now - t.moved_ms > take_after) {
				epoch := t.head + 1
				tr0 := time.sys_mono_now()
				was_released := t.released
				age_ms := now - t.moved_ms
				q, _ := fs_tenure_append(srv, jn, tstream, mut t, fs_tenure_record(srv, t,
					false, epoch, t.offset))
				if store.fab_trace_on() {
					eprintln('[fab-trace side=daemon step=tenure-take group=${group} seq=${q} head=${epoch - 1} released=${was_released} fresh=${fresh} age-ms=${age_ms} append-us=${(time.sys_mono_now() - tr0) / 1000} wall-us=${fab_trace_wall_us()}]')
				}
				if q > 0 {
					t.epoch = q
					t.holder = srv.node_id
					t.released = false
					took = true
				}
			}
			if t.held && fs_mono_ms() - t.renewed_ms > expire {
				lapsed = true
			}
		}
		offset := t.offset
		pmax, pdlq := fs_tenure_policy_known(t)
		t.mu.unlock()
		if took || deposed || lapsed {
			srv.mu.@lock()
			if took {
				t.held = true
				// §9.1: the group's subscriptions here run the tenure's policy
				// (one that declared nothing inherits it)
				fs_tenure_subs_policy_locked(mut srv, tenant, sname, group, pmax, pdlq)
				// the group resumes at the committed offset + 1 on one live
				// local subscriber (the §19.3 local assignment)
				mut best := -1
				for sid, sb in srv.subs {
					if sb.active && sb.tenant == tenant && sb.stream == sname && sb.group == group
						&& (best == -1 || sid < best) {
						best = sid
					}
				}
				mut sb := srv.subs[best] or { unsafe { nil } }
				if sb != unsafe { nil } {
					srv.assigns[key] = best
					sb.committed = offset
					sb.cursor = offset + 1
					sb.inflight = []i64{}
					sb.counted = false
					sb.charged = 0
					fs_pump_request_locked(mut srv, best)
				}
			} else {
				t.held = false
				fs_tenure_drop_delivery_locked(mut srv, tenant, sname, group)
			}
			srv.mu.unlock()
			fs_drain_pumps(mut srv)
			if store.fab_trace_on() {
				eprintln('[fab-trace side=daemon step=tenure-moved group=${group} took=${took} deposed=${deposed} lapsed=${lapsed} wall-us=${fab_trace_wall_us()}]')
			}
		}
		// #16: the first look is done, whatever it found — the group's
		// subscriptions still waiting for their subscribe reply get it
		srv.mu.@lock()
		undecided := !t.decided
		fs_tenure_decide_locked(mut srv, mut t, tenant, sname, group)
		srv.mu.unlock()
		if undecided {
			fs_drain_pumps(mut srv)
		}
		// §10.1 a hand-over is one release-and-take: the holder is woken by
		// its shutdown signal or its last subscriber leaving
		// (fs_tenure_hold_idle; the top of the loop releases), and a node that does not hold the
		// tenure waits on the tenure stream itself, so a release — or the
		// take that beat this node's — ends its wait when a voter applies it
		srv.mu.@lock()
		holding := t.held
		srv.mu.unlock()
		fresh = false
		if holding {
			fs_tenure_hold_idle(mut srv, tenant, sname, group, fs_tenure_lease_ms / 6)
		} else {
			if !warmed {
				warmed = true
				fs_tenure_warm(mut srv, tenant, sname, group, offset + 1)
			}
			fresh = fs_tenure_await(jn, tstream, mut t)
		}
	}
}

// fs_tenure_warm (cx-platform-fabric#28) — a node that waits on another
// node's tenure reads its group's stream once on the mount's journal handle,
// the handle its pump reads with after a take. On a placement mount that read
// asks the placement group where the stream lives; when this node's own voter
// does not lead the placement group the read is redirected and the handle
// opens its first session to the leader. Done at the take, that was 120-163
// ms between the take and the first delivery in 4 of 8 hand-overs on box-2
// (2-9 ms when the own voter led); done here, the route and the session exist
// when the release comes. The answer is not used. Once a mount: the session
// stays on the mount's handle.
fn fs_tenure_warm(mut srv FabricServer, tenant string, sname string, group string, from i64) {
	srv.mu.@lock()
	mut mount := srv.mounts[tenant] or {
		srv.mu.unlock()
		return
	}
	if mount.tenure_warm {
		srv.mu.unlock()
		return
	}
	mount.tenure_warm = true
	jelem := mount.journal_elem
	srv.mu.unlock()
	t0 := time.sys_mono_now()
	_ := store.journal_stdlib_builtin('journal-slice', [jelem, bus_int(from), bus_int(from),
		bus_str(sname)]) or { bus_null() }
	if store.fab_trace_on() {
		eprintln('[fab-trace side=daemon step=tenure-warm group=${group} from=${from} read-us=${(time.sys_mono_now() - t0) / 1000} wall-us=${fab_trace_wall_us()}]')
	}
}

// fs_tenure_tick_ms is the slice in which a tenure's holder looks for its
// shutdown and for a subscription's coming or going while it idles between
// two looks at the tenure stream.
const fs_tenure_tick_ms = i64(20)

// fs_tenure_hold_idle idles a tenure's holder for `ms` and answers whether
// the node still wants the tenure: false at once when the daemon is shutting
// down or the group's last subscriber here has left. It waits on a wake
// (fs_wake_wait: the shutdown signal's pipe and the tenure's own, which a
// subscription coming or going writes to), with a look at least every
// fs_tenure_idle_slice_ms. A look reads the shutdown flag and the
// subscriptions' generation with no lock; srv.mu is taken only when a
// subscription came or went.
fn fs_tenure_hold_idle(mut srv FabricServer, tenant string, sname string, group string, ms i64) bool {
	until := fs_mono_ms() + ms
	srv.mu.@lock()
	t := srv.tenures[fs_assign_key(tenant, sname, group)] or { unsafe { nil } }
	wake := if t != unsafe { nil } { t.wake_rd } else { -1 }
	srv.mu.unlock()
	mut gen := i64(-1)
	for {
		srv.tenure_idle_looks++
		if fs_stopping() {
			return false
		}
		if i64(srv.subs_gen) != gen {
			srv.mu.@lock()
			gen = i64(srv.subs_gen)
			live := fs_tenure_local_live_locked(srv, tenant, sname, group)
			srv.mu.unlock()
			if !live {
				return false
			}
		}
		left := until - fs_mono_ms()
		if left <= 0 {
			return true
		}
		fs_wake_wait(wake, if left < fs_tenure_idle_slice_ms { left } else { fs_tenure_idle_slice_ms })
	}
	return true
}

// fs_tenure_linger (cx-platform-fabric#31) — the wait of a tenure loop whose
// last local subscriber has left and whose release is appended: true when a
// local subscriber of the group comes back within `ms`, false at its end or
// at shutdown. A subscriber that comes meanwhile finds the key in
// srv.tenures, so no new loop is started for it: this loop takes the tenure
// again on its open journal handle. A new loop opens a handle of its own,
// and the handle's first read routes through the placement group: about
// 400 ms between a group subscribe and its take at box-2 load1 17, every one
// of 800 drains, and over the 3000 ms of a drain's receive at load1 25 (the
// ACKERR reds of 12-12, 'D 109 0'). A sibling on another node is not held up
// by the linger: the release went in before it.
fn fs_tenure_linger(mut srv FabricServer, tenant string, sname string, group string, ms i64) bool {
	until := fs_mono_ms() + ms
	srv.mu.@lock()
	t := srv.tenures[fs_assign_key(tenant, sname, group)] or { unsafe { nil } }
	wake := if t != unsafe { nil } { t.wake_rd } else { -1 }
	srv.mu.unlock()
	mut gen := i64(-1)
	for {
		if fs_stopping() {
			return false
		}
		if i64(srv.subs_gen) != gen {
			srv.mu.@lock()
			gen = i64(srv.subs_gen)
			live := fs_tenure_local_live_locked(srv, tenant, sname, group)
			srv.mu.unlock()
			if live {
				return true
			}
		}
		left := until - fs_mono_ms()
		if left <= 0 {
			return false
		}
		fs_wake_wait(wake, if left < fs_tenure_idle_slice_ms { left } else { fs_tenure_idle_slice_ms })
	}
	return false
}

// fs_tenure_linger_ms: how long a tenure loop keeps its key and its journal
// handle after its last local subscriber left (one lease)
const fs_tenure_linger_ms = fs_tenure_lease_ms

// cx-platform-fabric#28: the holder idles until it is woken, not in timer
// ticks. A 20 ms tick returned after 11-177 ms at load1 25-30 on box-2 (middle
// 77 ms between the signal and the release's start). A wake is an octet on a
// pipe: the shutdown signal's (process-wide, written by the signal handler
// and never read, so every holder sees it) and the tenure's own (written
// when a subscription comes or goes, read empty by its holder). A daemon
// whose shutdown comes with no signal (the stdin tether) is seen at the
// next fs_tenure_idle_slice_ms.
const fs_tenure_idle_slice_ms = i64(100)

#include <poll.h>

struct C.pollfd {
mut:
	fd      int
	events  i16
	revents i16
}

fn C.poll(fds &C.pollfd, nfds u32, timeout int) int

__global (
	// the shutdown wake: a pipe the signal handler writes one octet to
	g_fs_wake_on bool
	g_fs_wake_rd int
	g_fs_wake_wr int
	// the shutdown signals this process took since fs_tenure_wake_install
	g_fs_signalled int
	// the handler fs_tenure_wake_install replaced (the store's), run first
	g_fs_wake_prev    os.SignalHandler
	g_fs_wake_prev_on bool
)

// fs_wake_pipe makes a pipe whose ends do not block: (read, write), or
// (-1, -1)
fn fs_wake_pipe() (int, int) {
	mut fds := [2]int{}
	if C.pipe(&fds[0]) != 0 {
		return -1, -1
	}
	for fd in fds {
		fl := C.fcntl(fd, C.F_GETFL, 0)
		C.fcntl(fd, C.F_SETFL, fl | C.O_NONBLOCK)
		C.fcntl(fd, C.F_SETFD, C.FD_CLOEXEC)
	}
	return fds[0], fds[1]
}

fn fs_tenure_new() &FsTenure {
	rd, wr := fs_wake_pipe()
	return &FsTenure{
		mu:      sync.new_mutex()
		wake_rd: rd
		wake_wr: wr
	}
}

// fs_tenure_close_wake closes a tenure's wake pipe once no one writes to it:
// its thread has taken it out of srv.tenures under srv.mu
fn fs_tenure_close_wake(mut t FsTenure) {
	if t.wake_rd >= 0 {
		C.close(t.wake_rd)
		C.close(t.wake_wr)
	}
	t.wake_rd = -1
	t.wake_wr = -1
}

// fs_wake_poke writes one octet to a wake pipe; a full pipe is woken already
fn fs_wake_poke(fd int) {
	if fd >= 0 {
		b := u8(1)
		C.write(fd, &b, 1)
	}
}

// fs_subs_moved_locked — a subscription came or went (caller holds srv.mu):
// the generation moves and every tenure's holder is woken to look
fn fs_subs_moved_locked(mut srv FabricServer) {
	srv.subs_gen++
	for _, t in srv.tenures {
		fs_wake_poke(t.wake_wr)
	}
}

fn fs_wake_signal_handler(sig os.Signal) {
	if g_fs_wake_prev_on {
		g_fs_wake_prev(sig)
	}
	g_fs_signalled = g_fs_signalled + 1
	if g_fs_wake_on {
		fs_wake_poke(g_fs_wake_wr)
	}
}

// fs_tenure_wake_install puts the holders' wake on SIGTERM and SIGINT, after
// whatever handler is there (the store's shutdown flag): call it once, after
// svc_install_shutdown_signals. The handler writes one octet (write(2) is
// async-signal-safe) and returns.
pub fn fs_tenure_wake_install() {
	if g_fs_wake_on {
		return
	}
	rd, wr := fs_wake_pipe()
	if rd < 0 {
		return
	}
	g_fs_wake_rd = rd
	g_fs_wake_wr = wr
	g_fs_wake_on = true
	for sig in [os.Signal.term, os.Signal.int] {
		prev := os.signal_opt(sig, fs_wake_signal_handler) or { continue }
		// SIG_DFL (0) and SIG_IGN (1) are no handler to run
		if u64(voidptr(prev)) > 1 && sig == .term {
			g_fs_wake_prev = prev
			g_fs_wake_prev_on = true
		}
	}
}

// fs_stopping — the daemon is shutting down: the store's flag, or a signal
// the holders' wake took
fn fs_stopping() bool {
	return store.svc_shutdown_requested() || g_fs_signalled != 0
}

// fs_wake_wait waits up to `ms` for the shutdown wake or the tenure's own
// (`tenure_rd`, read empty when it woke)
fn fs_wake_wait(tenure_rd int, ms i64) {
	mut fds := [2]C.pollfd{}
	mut n := 0
	if g_fs_wake_on {
		fds[n] = C.pollfd{
			fd:     g_fs_wake_rd
			events: i16(C.POLLIN)
		}
		n++
	}
	if tenure_rd >= 0 {
		fds[n] = C.pollfd{
			fd:     tenure_rd
			events: i16(C.POLLIN)
		}
		n++
	}
	if n == 0 {
		time.sleep(ms * time.millisecond)
		return
	}
	if C.poll(&fds[0], u32(n), int(ms)) > 0 && tenure_rd >= 0 {
		mut buf := [64]u8{}
		for C.read(tenure_rd, &buf[0], 64) > 0 {
		}
	}
}

// fs_tenure_wait_ms names how long a node that does not hold a tenure waits
// on the tenure stream before it looks at the head again: one look interval
// (lease-ms / 6), or less when the lease it watches lapses sooner — the take
// needs more than lease-ms × (1 + ρ) on this node's clock since the head
// last moved (`moved_ms`). Never zero: a waiting read's wait is 1 or more.
fn fs_tenure_wait_ms(now i64, moved_ms i64) i64 {
	take_after := i64(f64(fs_tenure_lease_ms) * (1.0 + fs_tenure_rho))
	look := fs_tenure_lease_ms / 6
	left := take_after - (now - moved_ms) + 1
	if left < 1 {
		return 1
	}
	return if left < look { left } else { look }
}

// fs_tenure_await is the wait of a node that does not hold the tenure: a
// waiting read of the tenure stream past the head this node knows (journal.md
// §3.3 `since … {wait-ms:}`, answered by a voter when it has applied an entry
// there), for fs_tenure_wait_ms. An entry in the answer is noted as the head
// (fs_tenure_note_answer) and the wait answers true: the loop acts on it at
// once — a release is taken with one append, no read before it. With no
// entry the wait is never shorter than one tick, and a read that failed is
// not asked again for five.
fn fs_tenure_await(jn cx.Node, tstream string, mut t FsTenure) bool {
	t.mu.@lock()
	from := t.head + 1
	wait := fs_tenure_wait_ms(fs_mono_ms(), t.moved_ms)
	t.mu.unlock()
	began := fs_mono_ms()
	r := store.journal_stdlib_builtin('journal-since', [jn, bus_int(from), bus_str(tstream),
		cx.mk_map([session_kv('wait-ms', bus_str('${wait}'))])]) or { bus_null() }
	t.mu.@lock()
	noted := fs_tenure_note_answer(r, mut t)
	if noted && store.fab_trace_on() {
		eprintln('[fab-trace side=daemon step=tenure-seen head=${t.head} released=${t.released} holder=${t.holder} waited-ms=${fs_mono_ms() - began} wall-us=${fab_trace_wall_us()}]')
	}
	t.mu.unlock()
	if noted {
		return true
	}
	floor := if is_err_value(r) || !r.is_element() { fs_tenure_tick_ms * 5 } else { fs_tenure_tick_ms }
	spent := fs_mono_ms() - began
	if spent < floor {
		time.sleep((floor - spent) * time.millisecond)
	}
	return false
}
