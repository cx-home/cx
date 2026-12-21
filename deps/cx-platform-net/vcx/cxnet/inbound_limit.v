module cxnet

import code {
	EvalError,
	MatchEnv,
	duration_to_ns,
	eval_node,
	scalar_to_text,
}
import cx

// INBOUND REQUEST LIMITS (http.md §14.4, cx-platform-xap#22 slice 2).
//
// A `[limit …]` clause-child of `[?http-service]` declares one token bucket
// family. Each request that a limit applies to (its path starts with the
// limit's `route=`, or every request when there is none) takes one token from
// the bucket its key names; an empty bucket answers 429 with Retry-After, and
// the handler never runs. Keys:
//   ip        — the peer's address from the server's own socket (remote-addr,
//               §2.2), an IPv6 peer by its /64 prefix
//   route     — one bucket for the limit's route, shared by every peer
//   ip-route  — per peer, per limit
//   principal — per authenticated principal (slice 3): the identity the
//               resource's `[auth …]` answered — a string answer itself, or
//               the principal=/id=/did= attribute of an element answer. A
//               request with no identity (no `[auth]` on its resource, or an
//               answer that names no one) counts against its peer's ip. The
//               check runs after `[auth]`, before the handler.
//   principal-route — per principal, per limit (route= required)
// Buckets refill continuously at rate/per. The limits are LOCAL to the
// process; counters shared across nodes are a later slice.

// inbound_limit_keys — the `key=` values (http.md §14.4).
const inbound_limit_keys = ['ip', 'route', 'ip-route', 'principal', 'principal-route']

// is_principal — the limit is checked after `[auth …]` (inbound_principal_text).
fn (l InboundLimit) is_principal() bool {
	return l.key == 'principal' || l.key == 'principal-route'
}

// inbound_principal_text names the principal an `[auth …]` answer proved: a
// string (or other scalar) answer is its text; an element answer its
// principal=, id= or did= attribute. '' when the answer names no one (a bare
// true), so the request counts against its peer's ip.
fn inbound_principal_text(answer cx.Node) string {
	if answer.is_scalar_node() {
		x := answer.scalar_node().value
		if x.is_bool() {
			return ''
		}
		return if x.is_string() { x.string_value() } else { scalar_to_text(x) }
	}
	if answer.is_element() {
		el := answer.element()
		for name in ['principal', 'id', 'did'] {
			if v := el.attr_val(name) {
				return if v.is_string() { v.string_value() } else { scalar_to_text(v) }
			}
		}
	}
	return ''
}

pub struct InboundLimit {
pub:
	key    string
	route  string
	rate   int
	per_ns i64
	burst  int
}

// collect_inbound_limits reads every `[limit key=… rate=… per=… burst=… route=…]`
// child. A malformed limit refuses the declaration (fail loud, never an
// unlimited service the author meant to bound).
fn collect_inbound_limits(d cx.ProgramDirective, mut env MatchEnv) ![]InboundLimit {
	mut out := []InboundLimit{}
	for s in d.slots() {
		if s.kind != .positional {
			continue
		}
		if s.value is cx.ProgramLiteral {
			lit := s.value as cx.ProgramLiteral
			if lit.kind != .cx_element || lit.name() != 'limit' {
				continue
			}
			mut key := ''
			mut route := ''
			mut rate := i64(0)
			mut per_ns := i64(1_000_000_000)
			mut burst := i64(-1)
			for a in lit.attrs() {
				if a.name == 'per' && a.value is cx.ProgramLiteral {
					pl := a.value as cx.ProgramLiteral
					if pl.kind == .duration_lit {
						per_ns = duration_to_ns(pl.dur_val()) or {
							return EvalError{
								code:    'cx-err:CXER0001'
								message: '[?http-service] [limit] per= must be a positive duration'
							}
						}
						continue
					}
				}
				val := eval_node(a.value, mut env)!
				mut sv := ''
				if val.is_scalar_node() {
					x := val.scalar_node().value
					sv = if x.is_string() { x.string_value() } else { scalar_to_text(x) }
				}
				match a.name {
					'key' {
						key = sv
					}
					'route' {
						route = sv
					}
					'rate' {
						rate = sv.i64()
					}
					'burst' {
						burst = sv.i64()
					}
					'per' {
						per_ns = inbound_duration_ns(sv) or {
							return EvalError{
								code:    'cx-err:CXER0001'
								message: '[?http-service] [limit] per= must be a duration like 1s, 500ms or 1m (got `${sv}`)'
							}
						}
					}
					else {
						return EvalError{
							code:    'cx-err:CXER0001'
							message: '[?http-service] [limit] takes key=, rate=, per=, burst= and route= (got `${a.name}=`)'
						}
					}
				}
			}
			out << inbound_limit_make(key, route, rate, per_ns, burst, '[?http-service]')!
		}
	}
	return out
}

// LimitsJournalSpec is a [?http-service]'s `[limits-journal url= stream= tenant= share=]`
// child (http.md §14.4, cx-platform-xap#27): the journal its refusal episodes
// are recorded on (`<stream>.limits`) and, with `share=`, the period at which
// its buckets' consumption is exchanged with the other nodes on the same
// journal stream (`<stream>.limits-share`). `url` '' = none declared.
pub struct LimitsJournalSpec {
pub:
	url      string
	stream   string
	tenant   string // '' = the service's name
	share_ms i64
}

// collect_limits_journal reads the `[limits-journal …]` child (at most one). It
// journals the `[limit]` buckets, so it refuses without one (CXER0001), as it
// does an unknown attribute, a missing url= and a share= outside 50ms..60s.
fn collect_limits_journal(d cx.ProgramDirective, has_limits bool, mut env MatchEnv) !LimitsJournalSpec {
	mut out := LimitsJournalSpec{}
	mut seen := false
	for s in d.slots() {
		if s.kind != .positional {
			continue
		}
		if s.value !is cx.ProgramLiteral {
			continue
		}
		lit := s.value as cx.ProgramLiteral
		if lit.kind != .cx_element || lit.name() != 'limits-journal' {
			continue
		}
		if seen {
			return EvalError{
				code:    'cx-err:CXER0001'
				message: '[?http-service] takes one [limits-journal] child'
			}
		}
		seen = true
		mut url := ''
		mut stream := 'http'
		mut tenant := ''
		mut share_ms := i64(0)
		for a in lit.attrs() {
			if a.name == 'share' && a.value is cx.ProgramLiteral {
				pl := a.value as cx.ProgramLiteral
				if pl.kind == .duration_lit {
					ns := duration_to_ns(pl.dur_val()) or { i64(0) }
					share_ms = limits_share_ms_of(ns, '${ns}ns')!
					continue
				}
			}
			val := eval_node(a.value, mut env)!
			mut sv := ''
			if val.is_scalar_node() {
				x := val.scalar_node().value
				sv = if x.is_string() { x.string_value() } else { scalar_to_text(x) }
			}
			match a.name {
				'url' {
					url = sv
				}
				'stream' {
					stream = sv
				}
				'tenant' {
					tenant = sv
				}
				'share' {
					ns := inbound_duration_ns(sv) or {
						return EvalError{
							code:    'cx-err:CXER0001'
							message: '[?http-service] [limits-journal] share= must be a duration like 500ms or 1s (got `${sv}`)'
						}
					}
					share_ms = limits_share_ms_of(ns, sv)!
				}
				else {
					return EvalError{
						code:    'cx-err:CXER0001'
						message: '[?http-service] [limits-journal] takes url=, stream=, tenant= and share= (got `${a.name}=`)'
					}
				}
			}
		}
		if url == '' {
			return EvalError{
				code:    'cx-err:CXER0001'
				message: '[?http-service] [limits-journal] needs url= (the journal the refusal episodes are recorded on)'
			}
		}
		if stream == '' {
			return EvalError{
				code:    'cx-err:CXER0001'
				message: '[?http-service] [limits-journal] stream= must not be empty'
			}
		}
		if !has_limits {
			return EvalError{
				code:    'cx-err:CXER0001'
				message: '[?http-service] [limits-journal] journals the [limit] buckets — this service declares no [limit]'
			}
		}
		out = LimitsJournalSpec{
			url:      url
			stream:   stream
			tenant:   tenant
			share_ms: share_ms
		}
	}
	return out
}

fn limits_share_ms_of(ns i64, txt string) !i64 {
	ms := ns / 1_000_000
	if ms < 50 || ms > 60_000 {
		return EvalError{
			code:    'cx-err:CXER0001'
			message: '[?http-service] [limits-journal] share= is 50ms..60s (got `${txt}`)'
		}
	}
	return ms
}

// inbound_limit_make validates one limit (http.md §14.4); `ctx` names the
// declaring surface in a refusal. A malformed limit refuses (CXER0001).
fn inbound_limit_make(key string, route string, rate i64, per_ns i64, burst_in i64, ctx string) !InboundLimit {
	if key !in inbound_limit_keys {
		return EvalError{
			code:    'cx-err:CXER0001'
			message: '${ctx} [limit] key= must be ip, route, ip-route, principal or principal-route (got `${key}`)'
		}
	}
	if key in ['route', 'ip-route', 'principal-route'] && route == '' {
		return EvalError{
			code:    'cx-err:CXER0001'
			message: '${ctx} [limit key=${key}] needs route= (the path prefix the bucket counts)'
		}
	}
	if rate < 1 || per_ns < 1 {
		return EvalError{
			code:    'cx-err:CXER0001'
			message: '${ctx} [limit] rate= must be at least 1 per a positive per= (got rate=${rate})'
		}
	}
	mut burst := burst_in
	if burst < 0 {
		burst = rate
	}
	if burst < 1 {
		return EvalError{
			code:    'cx-err:CXER0001'
			message: '${ctx} [limit] burst= must be at least 1 (got ${burst})'
		}
	}
	return InboundLimit{
		key:    key
		route:  route
		rate:   int(rate)
		per_ns: per_ns
		burst:  int(burst)
	}
}

// inbound_limit_items flattens a sequence/array value to its items. A written
// `([limit …], [limit …])` reaches a builtin as the program layer's
// `__cx_seq__` envelope element (cx.marker_seq_name), not a SequenceNode, so a
// read that only knew SequenceNode refused it. Non-element leaves stay, so the
// caller refuses them by name instead of dropping them.
fn inbound_limit_items(v cx.Node) []cx.Node {
	kids := if v.is_sequence_node() {
		v.sequence_node().items
	} else if v.is_array_node() {
		v.array_node().items
	} else if v.is_element() && v.element().name in [cx.marker_seq_name, cx.marker_arr_name] {
		v.element().items
	} else {
		return [v]
	}
	mut out := []cx.Node{}
	for it in kids {
		out << inbound_limit_items(it)
	}
	return out
}

// inbound_limits_of reads limits handed as a VALUE — one `[limit …]` element or
// a sequence of them, with the attributes [?http-service]'s clause children
// take — for a serve surface whose options are values (`[$xap:serve]`'s
// `limits:`, xap.md). `ctx` names that surface in a refusal.
pub fn inbound_limits_of(v cx.Node, ctx string) ![]InboundLimit {
	items := if v.is_sequence_node() || v.is_array_node() || v.is_element() {
		inbound_limit_items(v)
	} else {
		return EvalError{
			code:    'cx-err:CXER0001'
			message: '${ctx} expects a [limit …] element or a sequence of them'
		}
	}
	mut out := []InboundLimit{}
	for it in items {
		if !it.is_element() || it.element().name != 'limit' {
			return EvalError{
				code:    'cx-err:CXER0001'
				message: '${ctx} expects [limit …] elements, got a ${it.kind().name()}${if it.is_element() { " named [" + it.element().name + "]" } else { "" }}'
			}
		}
		el := it.element()
		mut key := ''
		mut route := ''
		mut rate := i64(0)
		mut per_ns := i64(1_000_000_000)
		mut burst := i64(-1)
		for a in el.attrs {
			sv := if a.value.is_string() { a.value.string_value() } else { scalar_to_text(a.value) }
			match a.name {
				'key' {
					key = sv
				}
				'route' {
					route = sv
				}
				'rate' {
					rate = sv.i64()
				}
				'burst' {
					burst = sv.i64()
				}
				'per' {
					per_ns = inbound_duration_ns(sv) or {
						duration_to_ns(sv) or {
							return EvalError{
								code:    'cx-err:CXER0001'
								message: '${ctx} [limit] per= must be a duration like 1s, 500ms or 1m (got `${sv}`)'
							}
						}
					}
				}
				else {
					return EvalError{
						code:    'cx-err:CXER0001'
						message: '${ctx} [limit] takes key=, rate=, per=, burst= and route= (got `${a.name}=`)'
					}
				}
			}
		}
		out << inbound_limit_make(key, route, rate, per_ns, burst, ctx)!
	}
	return out
}

// inbound_duration_ns reads `250ms`, `1s`, `2m`, `1h` (a bare number is seconds).
fn inbound_duration_ns(s string) ?i64 {
	t := s.trim_space()
	if t == '' {
		return none
	}
	mut num := t
	mut unit := i64(1_000_000_000)
	if t.ends_with('ms') {
		num = t[..t.len - 2]
		unit = 1_000_000
	} else if t.ends_with('s') {
		num = t[..t.len - 1]
	} else if t.ends_with('m') {
		num = t[..t.len - 1]
		unit = 60_000_000_000
	} else if t.ends_with('h') {
		num = t[..t.len - 1]
		unit = 3_600_000_000_000
	}
	for c in num {
		if !c.is_digit() {
			return none
		}
	}
	if num == '' {
		return none
	}
	return num.i64() * unit
}

// inbound_ip_key is the bucket key of a peer address `<ip>:<port>` /
// `[<v6>]:<port>`: the IPv4 address, or the IPv6 /64 prefix (one subscriber's
// allocation; per-address buckets would let one host walk its /64).
fn inbound_ip_key(peer string) string {
	if peer.starts_with('[') {
		end := peer.index(']') or { return peer }
		addr := peer[1..end]
		return 'v6:' + inbound_v6_prefix64(addr)
	}
	if i := peer.last_index(':') {
		return peer[..i]
	}
	return peer
}

// inbound_v6_prefix64 expands `addr` enough to name its first four groups.
fn inbound_v6_prefix64(addr string) string {
	a := if i := addr.index('%') { addr[..i] } else { addr }
	mut head := a
	mut tail := ''
	if dc := a.index('::') {
		head = a[..dc]
		tail = a[dc + 2..]
	}
	mut hg := if head == '' { []string{} } else { head.split(':') }
	tg := if tail == '' { []string{} } else { tail.split(':') }
	if a.contains('::') {
		missing := 8 - hg.len - tg.len
		for _ in 0 .. missing {
			hg << '0'
		}
		hg << tg
	}
	mut g := []string{}
	for i in 0 .. 4 {
		v := if i < hg.len { hg[i] } else { '0' }
		g << v.to_lower().trim_left('0')
	}
	return g.join(':') + '::/64'
}
