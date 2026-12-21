module cxnet

import hash.fnv1a
import time

// InboundLimiter — the token buckets of one listener's `[limit …]` children
// (http.md §14.4, cx-platform-xap#22). One lock (cx_ulock: every executor
// admits through it, so a FIFO hand-off mutex would queue them behind
// wake-ups), and admit allocates nothing but the bucket's owner: one table per
// limit keyed by the owner, never a composed key. A listener without limits
// has no limiter at all (zero cost).
@[heap]
pub struct InboundLimiter {
mut:
	limits []InboundLimit
	lk     voidptr
	// per limit (same index): the bucket owner -> its bucket; key=route has
	// one owner, ''
	tables []map[string]InboundBucket
	// inserts since the last sweep of idle (full) buckets — the map stays
	// bounded by the peers active within a refill window, not every peer ever
	inserts int
	refused u64
	// principal limits exist: invoke_handler runs admit_principal after [auth]
	principal bool
	// principal per limit (is_principal, read once)
	is_p []bool
	// the refusal journal (http.md §14.4, cx-platform-xap#22 slice 4): with a
	// sink set, each bucket's refusal EPISODE is reported twice — when its first
	// refusal happens and when it ends (the bucket admits again, or refills
	// idle and is forgotten) with the episode's count. A flood of refusals
	// costs two records per bucket, never one per request. No sink: no
	// tracking at all.
	sink     InboundRefusalSink = unsafe { nil }
	sink_arg voidptr
	// open episodes, keyed '<limit>|<owner>'
	episodes map[string]u64
	// counters shared across nodes (http.md §14.4, cx-platform-xap#22 slice
	// 6): with sharing on, every admitted token is also counted here until
	// share_export hands the counts to the surface's medium; share_import
	// debits the buckets by what the other nodes took.
	sharing  bool
	consumed map[string]u64
}

// InboundShare is one bucket's consumption on one node since its last export:
// `key` is the bucket ('<limit>|<owner>'), `n` the tokens taken.
pub struct InboundShare {
pub:
	key string
	n   u64
}

fn C.cx_ulock_new() voidptr
fn C.cx_ulock_lock_p(u voidptr)
fn C.cx_ulock_unlock_p(u voidptr)

// InboundRefusal is one refusal-episode record (InboundLimiter.set_refusal_sink).
pub struct InboundRefusal {
pub:
	// cleared: false = the episode's first refusal, true = its end
	cleared bool
	// the limit's position among the surface's limits, its key kind and route
	limit int
	key   string
	route string
	// the bucket's owner: the peer address (an IPv6 peer's /64) for key=ip and
	// ip-route, `p:<principal>` or `ip:<address>` for the principal keys, ''
	// for key=route (one bucket shared by every peer)
	bucket string
	// the first refusal's Retry-After seconds (cleared: 0)
	retry_after int
	// the refusals in the episode (1 on its first record)
	refused u64
}

// InboundRefusalSink receives refusal-episode records, called on the thread
// that admitted the request (a reactor or an executor) after the limiter's
// lock is released: a sink hands the record off and returns.
pub type InboundRefusalSink = fn (r InboundRefusal, arg voidptr)

struct InboundBucket {
mut:
	tokens f64
	last   i64
}

const inbound_sweep_at = 4096

fn new_inbound_limiter(limits []InboundLimit) &InboundLimiter {
	if limits.len == 0 {
		return unsafe { nil }
	}
	mut tables := []map[string]InboundBucket{cap: limits.len}
	for _ in limits {
		tables << map[string]InboundBucket{}
	}
	return &InboundLimiter{
		limits:    limits
		lk:        C.cx_ulock_new()
		tables:    tables
		is_p:      limits.map(it.is_principal())
		principal: limits.any(it.is_principal())
	}
}

// admit takes one token from every bucket that applies to this request, or
// none: 0 = admitted; otherwise the whole seconds until the emptiest bucket
// holds a token (the Retry-After, at least 1).
fn (mut l InboundLimiter) admit(peer string, raw_path string) int {
	mut ipk := ''
	for i, lim in l.limits {
		if !l.is_p[i] && lim.key != 'route' {
			ipk = inbound_ip_key(peer)
			break
		}
	}
	return l.take(false, ipk, raw_path)
}

// admit_principal is admit for the principal-keyed limits, once `[auth …]`
// has answered (http.md §14.4): `principal` is inbound_principal_text of the
// answer, '' when the request proved no one (it then counts against its
// peer's ip, in a bucket apart from key=ip's).
fn (mut l InboundLimiter) admit_principal(principal string, peer string, raw_path string) int {
	who := if principal != '' { 'p:' + principal } else { 'ip:' + inbound_ip_key(peer) }
	return l.take(true, who, raw_path)
}

// inbound_applies: limit `lim` counts a request for `path` in this pass (the
// address pass or, after [auth], the principal pass).
@[inline]
fn inbound_applies(lim InboundLimit, is_p bool, principal_pass bool, path string) bool {
	if is_p != principal_pass {
		return false
	}
	return lim.route == '' || path.starts_with(lim.route)
}

// take takes one token from each bucket that applies, or none (see admit).
// `owner` is the bucket owner of every keyed limit in the pass (the peer's
// address key, or the principal's); key=route's owner is ''.
fn (mut l InboundLimiter) take(principal_pass bool, owner string, raw_path string) int {
	path := if q := raw_path.index('?') { raw_path[..q] } else { raw_path }
	now := time.sys_mono_now()
	mut wait_ns := i64(0)
	mut n := 0
	// the refilled buckets of the first 8 limits that apply, so the commit
	// below does not look them up again
	mut cur := [8]InboundBucket{}
	mut fresh := [8]bool{}
	C.cx_ulock_lock_p(l.lk)
	for i, lim in l.limits {
		if !inbound_applies(lim, l.is_p[i], principal_pass, path) {
			continue
		}
		o := if lim.key == 'route' { '' } else { owner }
		mut isnew := false
		b0 := l.tables[i][o] or {
			isnew = true
			InboundBucket{
				tokens: f64(lim.burst)
				last:   now
			}
		}
		b := inbound_refill(b0, lim, now)
		if n < 8 {
			cur[n] = b
			fresh[n] = isnew
		}
		n++
		if b.tokens < 1.0 {
			need := i64((1.0 - b.tokens) * f64(lim.per_ns) / f64(lim.rate))
			if need > wait_ns {
				wait_ns = need
			}
		}
	}
	if n == 0 {
		C.cx_ulock_unlock_p(l.lk)
		return 0
	}
	admitted := wait_ns == 0
	secs0 := int((wait_ns + 999_999_999) / 1_000_000_000)
	secs := if secs0 < 1 { 1 } else { secs0 }
	track := l.sink != unsafe { nil } && (!admitted || l.episodes.len > 0)
	mut evs := []InboundRefusal{}
	mut j := 0
	for i, lim in l.limits {
		if !inbound_applies(lim, l.is_p[i], principal_pass, path) {
			continue
		}
		o := if lim.key == 'route' { '' } else { owner }
		mut b := InboundBucket{}
		if j < 8 {
			b = cur[j]
			if fresh[j] {
				l.inserts++
			}
		} else {
			b = inbound_refill(l.tables[i][o] or {
				l.inserts++
				InboundBucket{
					tokens: f64(lim.burst)
					last:   now
				}
			}, lim, now)
		}
		j++
		empty := b.tokens < 1.0
		if admitted {
			b.tokens -= 1.0
			if l.sharing {
				ck := '${i}|${o}'
				l.consumed[ck] = (l.consumed[ck] or { u64(0) }) + 1
			}
		}
		l.tables[i][o] = b
		if track {
			k := '${i}|${o}'
			if admitted {
				if c := l.episodes[k] {
					evs << l.refusal_record(k, true, 0, c)
					l.episodes.delete(k)
				}
			} else if empty {
				c := (l.episodes[k] or { u64(0) }) + 1
				l.episodes[k] = c
				if c == 1 {
					evs << l.refusal_record(k, false, secs, 1)
				}
			}
		}
	}
	if !admitted {
		l.refused++
	}
	if l.inserts >= inbound_sweep_at {
		l.sweep(now, mut evs)
	}
	C.cx_ulock_unlock_p(l.lk)
	for ev in evs {
		l.sink(ev, l.sink_arg)
	}
	return if admitted { 0 } else { secs }
}

// inbound_refill: bucket `b` refilled at its limit's rate up to `now`, capped
// at the burst.
@[inline]
fn inbound_refill(b InboundBucket, lim InboundLimit, now i64) InboundBucket {
	mut t := b.tokens + f64(now - b.last) * f64(lim.rate) / f64(lim.per_ns)
	if t > f64(lim.burst) {
		t = f64(lim.burst)
	}
	return InboundBucket{
		tokens: t
		last:   now
	}
}

// refusal_record builds the record for bucket key `k` ('<limit>|<owner>').
fn (l &InboundLimiter) refusal_record(k string, cleared bool, retry int, n u64) InboundRefusal {
	i := k.all_before('|').int()
	lim := if i >= 0 && i < l.limits.len { l.limits[i] } else { InboundLimit{} }
	return InboundRefusal{
		cleared:     cleared
		limit:       i
		key:         lim.key
		route:       lim.route
		bucket:      k.all_after('|')
		retry_after: retry
		refused:     n
	}
}

// set_refusal_sink turns the refusal journal on (http.md §14.4): `sink` gets
// each bucket's episode records (see InboundLimiter.sink).
pub fn (mut l InboundLimiter) set_refusal_sink(sink InboundRefusalSink, arg voidptr) {
	if l == unsafe { nil } {
		return
	}
	C.cx_ulock_lock_p(l.lk)
	l.sink = sink
	l.sink_arg = arg
	C.cx_ulock_unlock_p(l.lk)
}

// flush_refusals ends every open episode whose bucket holds a token again by
// now (or was forgotten): a surface calls it from a timer, so an episode whose
// peer went quiet is closed in the journal without waiting for that peer's
// next request or the next sweep.
pub fn (mut l InboundLimiter) flush_refusals() {
	if l == unsafe { nil } || l.sink == unsafe { nil } {
		return
	}
	now := time.sys_mono_now()
	mut evs := []InboundRefusal{}
	C.cx_ulock_lock_p(l.lk)
	mut done := []string{}
	for k, n in l.episodes {
		i := k.all_before('|').int()
		if i < 0 || i >= l.limits.len {
			continue
		}
		b := l.tables[i][k.all_after('|')] or {
			done << k
			evs << l.refusal_record(k, true, 0, n)
			continue
		}
		lim := l.limits[i]
		if b.tokens + f64(now - b.last) * f64(lim.rate) / f64(lim.per_ns) >= 1.0 {
			done << k
			evs << l.refusal_record(k, true, 0, n)
		}
	}
	for k in done {
		l.episodes.delete(k)
	}
	C.cx_ulock_unlock_p(l.lk)
	for ev in evs {
		l.sink(ev, l.sink_arg)
	}
}

// sweep forgets every bucket that has refilled to its burst (an idle peer's
// bucket is indistinguishable from a fresh one). Under the lock.
fn (mut l InboundLimiter) sweep(now i64, mut evs []InboundRefusal) {
	for i, lim in l.limits {
		mut gone := []string{}
		for o, b in l.tables[i] {
			if inbound_refill(b, lim, now).tokens >= f64(lim.burst) {
				gone << o
			}
		}
		for o in gone {
			l.tables[i].delete(o)
			k := '${i}|${o}'
			if n := l.episodes[k] {
				evs << l.refusal_record(k, true, 0, n)
				l.episodes.delete(k)
			}
		}
	}
	l.inserts = 0
}

// inbound_refusal is the 429 the limiter answers in place of the handler.
fn inbound_refusal(retry_after int) WireResp {
	return WireResp{
		status:  429
		headers: [
			WireHeader{
				name:  'Retry-After'
				value: '${retry_after}'
			},
			WireHeader{
				name:  'Content-Type'
				value: 'text/plain; charset=utf-8'
			},
		]
		body:    'too many requests\n'
	}
}

// new_inbound_limiter_of — the limiter for limits a serve surface was handed as
// a value (`[$xap:serve]`'s `limits:`); nil when there are none.
pub fn new_inbound_limiter_of(limits []InboundLimit) &InboundLimiter {
	return new_inbound_limiter(limits)
}

// has_principal_limits — a principal-keyed limit exists, so the surface checks
// admit_principal_wire once it knows the request's principal.
pub fn (l &InboundLimiter) has_principal_limits() bool {
	return l != unsafe { nil } && l.principal
}

// admit_principal_wire — the principal-keyed limits for one request (http.md
// §14.4): the 429 answer when a bucket is empty, none when admitted.
// `principal` '' counts the request against its peer's address.
pub fn (mut l InboundLimiter) admit_principal_wire(principal string, peer string, raw_path string) ?WireResp {
	if l == unsafe { nil } || !l.principal {
		return none
	}
	retry := l.admit_principal(principal, peer, raw_path)
	if retry > 0 {
		return inbound_refusal(retry)
	}
	return none
}

// share_on counts every admitted token for share_export (slice 6).
pub fn (mut l InboundLimiter) share_on() {
	if l == unsafe { nil } {
		return
	}
	C.cx_ulock_lock_p(l.lk)
	l.sharing = true
	C.cx_ulock_unlock_p(l.lk)
}

// fingerprint names the limits' configuration (key, route, rate, per, burst
// of each, in order): nodes exchange consumption only between limiters that
// declare the same limits, since a bucket key names a limit by its position.
pub fn (l &InboundLimiter) fingerprint() string {
	if l == unsafe { nil } {
		return ''
	}
	mut parts := []string{}
	for lim in l.limits {
		parts << '${lim.key}|${lim.route}|${lim.rate}|${lim.per_ns}|${lim.burst}'
	}
	return fnv1a.sum64_string(parts.join(';')).hex()
}

// share_export answers this node's consumption since the last export and
// resets it.
pub fn (mut l InboundLimiter) share_export() []InboundShare {
	if l == unsafe { nil } {
		return []
	}
	C.cx_ulock_lock_p(l.lk)
	mut out := []InboundShare{cap: l.consumed.len}
	for k, n in l.consumed {
		out << InboundShare{k, n}
	}
	l.consumed.clear()
	C.cx_ulock_unlock_p(l.lk)
	return out
}

// share_import debits this node's buckets by the tokens other nodes took: a
// bucket may go below zero (down to -burst), and then refuses until the
// refill has paid the debt — so across N nodes the limit holds to within what
// the others admitted since their last export.
pub fn (mut l InboundLimiter) share_import(recs []InboundShare) {
	if l == unsafe { nil } || recs.len == 0 {
		return
	}
	now := time.sys_mono_now()
	C.cx_ulock_lock_p(l.lk)
	for r in recs {
		if !r.key.contains('|') {
			continue
		}
		i := r.key.all_before('|').int()
		if i < 0 || i >= l.limits.len {
			continue
		}
		o := r.key.all_after('|')
		lim := l.limits[i]
		mut b := l.tables[i][o] or {
			l.inserts++
			InboundBucket{
				tokens: f64(lim.burst)
				last:   now
			}
		}
		b.tokens += f64(now - b.last) * f64(lim.rate) / f64(lim.per_ns)
		if b.tokens > f64(lim.burst) {
			b.tokens = f64(lim.burst)
		}
		b.last = now
		b.tokens -= f64(r.n)
		if b.tokens < -f64(lim.burst) {
			b.tokens = -f64(lim.burst)
		}
		l.tables[i][o] = b
	}
	C.cx_ulock_unlock_p(l.lk)
}

// inbound_duration_of reads a limit duration (1s, 500ms, 1m, 1h) for a surface
// option beside its limits (xap's `limits-share: {sync: …}`).
pub fn inbound_duration_of(s string) ?i64 {
	return inbound_duration_ns(s)
}

// admit_wire — the address- and route-keyed limits for one request, as the
// listener checks them (http.md §14.4): the 429 answer when a bucket is empty,
// none when admitted.
pub fn (mut l InboundLimiter) admit_wire(peer string, raw_path string) ?WireResp {
	if l == unsafe { nil } {
		return none
	}
	retry := l.admit(peer, raw_path)
	if retry > 0 {
		return inbound_refusal(retry)
	}
	return none
}
