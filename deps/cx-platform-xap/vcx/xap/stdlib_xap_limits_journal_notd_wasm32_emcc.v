@[has_globals]
module xap

import cx
import cxnet
import os
import rand
import store
import sync
import time
import fabric { fabric_stdlib_builtin }
import code {
	bus_str,
	el_attr_str,
	is_err_value,
	map_get_node,
	mk_attr,
	mk_elem,
}

// stdlib_xap_limits_journal_notd_wasm32_emcc.v — the refusal journal of serve's
// `limits:` (cx-platform-xap#22 slice 4, xap.md §3.1): on a journal-bound
// runtime every bucket's refusal EPISODE is recorded on the stream's `.limits`
// companion — `[limit-refused …]` at its first refusal, `[limit-cleared …
// refused=N]` when the bucket admits again or refills idle. A flood costs two
// records per bucket, never one per refused request. The limiter reports on
// the admitting thread (a reactor for the address keys); the records wait in a
// bounded queue and a once-a-second drain publishes them, so a reactor never
// writes the journal.

const xap_limits_queue_cap = 4096

@[heap]
struct XapLimitJournal {
mut:
	mu      &sync.Mutex = unsafe { nil }
	recs    []cxnet.InboundRefusal
	dropped u64
	rt      &XapRuntime           = unsafe { nil }
	lim     &cxnet.InboundLimiter = unsafe { nil }
	// slice 6, `limits-share:`: this node's consumption goes out on the
	// stream's `.limits-share` companion every `sync_ms`, and the other nodes'
	// comes back from it (read from `cursor`, the last seq seen)
	journal bool
	share   bool
	sync_ms i64 = 1000
	node    string
	fp      string
	cursor  i64
	// the authority the records are written under: `xap:limits` for a serve's
	// limits:, `http:limits` for a [?http-service]'s [limits-journal]
	authority string = 'xap:limits'
}

__global (
	// rooted here: the drain thread and the limiter's sink argument point at them
	xap_serve_limit_journals map[int]&XapLimitJournal
)

fn xap_limits_stream(rt &XapRuntime) string {
	return rt.journal_stream + '.limits'
}

fn xap_limit_refusal_sink(r cxnet.InboundRefusal, arg voidptr) {
	mut j := unsafe { &XapLimitJournal(arg) }
	j.mu.lock()
	if j.recs.len < xap_limits_queue_cap {
		j.recs << r
	} else {
		j.dropped++
	}
	j.mu.unlock()
}

// xap_limit_event is a record's journal event.
fn xap_limit_event(r cxnet.InboundRefusal) cx.Node {
	mut attrs := [mk_attr('limit', '${r.limit}'), mk_attr('key', r.key)]
	if r.route != '' {
		attrs << mk_attr('route', r.route)
	}
	attrs << mk_attr('bucket', r.bucket)
	if r.cleared {
		attrs << mk_attr('refused', '${r.refused}')
		return mk_elem('limit-cleared', attrs, [])
	}
	attrs << mk_attr('retry-after', '${r.retry_after}')
	return mk_elem('limit-refused', attrs, [])
}

// xap_limits_journal_publish records one event on the runtime's `.limits`
// stream, attributed to the bucket's principal (else `anonymous`), authority
// `xap:limits`.
fn xap_limits_journal_publish(rt &XapRuntime, ev cx.Node, bucket string, authority string) {
	mut keys := []string{}
	mut vals := []cx.Node{}
	if !rt.journal_remote {
		who := if bucket.starts_with('p:') { bucket[2..] } else { 'anonymous' }
		keys << 'actor'
		vals << bus_str(who)
		keys << 'authority'
		vals << bus_str(authority)
	}
	fabric_stdlib_builtin('fabric-publish', [rt.journal_fab, bus_str(xap_limits_stream(rt)),
		mk_elem('event', [], [ev]), xap_map_node(keys, vals)]) or {}
}

// xap_limits_journal_drain closes the episodes whose buckets refilled, then
// publishes every queued record (and an overflow record when the queue was
// full).
fn xap_limits_journal_drain(mut j XapLimitJournal) {
	mut l := j.lim
	l.flush_refusals()
	j.mu.lock()
	recs := j.recs.clone()
	j.recs.clear()
	dropped := j.dropped
	j.dropped = 0
	j.mu.unlock()
	for r in recs {
		xap_limits_journal_publish(j.rt, xap_limit_event(r), r.bucket, j.authority)
	}
	if dropped > 0 {
		xap_limits_journal_publish(j.rt, mk_elem('limit-journal-overflow', [
			mk_attr('dropped', '${dropped}'),
		], []), '', j.authority)
	}
}

fn xap_limits_journal_loop(mut j XapLimitJournal, carry code.CapCarry) {
	code.caps_thread_adopt(carry)
	tick := if j.share && j.sync_ms < 1000 { j.sync_ms } else { i64(1000) }
	mut since_drain := i64(0)
	for {
		time.sleep(tick * time.millisecond)
		if j.share {
			xap_limits_share_step(mut j)
		}
		since_drain += tick
		if j.journal && since_drain >= 1000 {
			since_drain = 0
			xap_limits_journal_drain(mut j)
		}
	}
}

fn xap_limits_share_stream(rt &XapRuntime) string {
	return rt.journal_stream + '.limits-share'
}

// xap_limits_share_step publishes this node's consumption since the last step
// and debits the limiter by every other node's that arrived since.
fn xap_limits_share_step(mut j XapLimitJournal) {
	mut l := j.lim
	out := l.share_export()
	if out.len > 0 {
		mut takes := []cx.Node{cap: out.len}
		for t in out {
			takes << mk_elem('take', [mk_attr('bucket', t.key), mk_attr('n', '${t.n}')], [])
		}
		mut keys := []string{}
		mut vals := []cx.Node{}
		if !j.rt.journal_remote {
			keys << 'actor'
			vals << bus_str('anonymous')
			keys << 'authority'
			vals << bus_str(j.authority)
		}
		r := fabric_stdlib_builtin('fabric-publish', [j.rt.journal_fab, bus_str(xap_limits_share_stream(j.rt)),
			mk_elem('event', [], [
				mk_elem('limit-share', [mk_attr('node', j.node), mk_attr('fp', j.fp)], takes),
			]), xap_map_node(keys, vals)]) or { cx.mk_null() }
		$if xap_limits_trace ? {
			eprintln('limits-share publish: ${code.render_canonical(r)}')
		}
	}
	xap_limits_share_read(mut j)
}

// xap_limits_share_read imports the `[limit-share …]` records past the cursor
// that another node with the same limits published.
fn xap_limits_share_read(mut j XapLimitJournal) {
	if !j.rt.has_journal_handle {
		return
	}
	entries := store.journal_stdlib_builtin('journal-since', [j.rt.journal_handle,
		store.jrn_int(int(j.cursor + 1)), store.jrn_str(xap_limits_share_stream(j.rt))]) or { return }
	if is_err_value(entries) {
		return
	}
	mut recs := []cxnet.InboundShare{}
	for n in xap_gc_flatten(entries) {
		if n.is_element() {
			seq := el_attr_str(n.element(), 'seq').i64()
			if seq > j.cursor {
				j.cursor = seq
			}
		}
		ev := xap_push_find(n, ['limit-share']) or { continue }
		if el_attr_str(ev, 'node') == j.node || el_attr_str(ev, 'fp') != j.fp {
			continue
		}
		for t in ev.items {
			if !t.is_element() || t.element().name != 'take' {
				continue
			}
			te := t.element()
			recs << cxnet.InboundShare{
				key: el_attr_str(te, 'bucket')
				n:   el_attr_str(te, 'n').u64()
			}
		}
	}
	mut l := j.lim
	l.share_import(recs)
}

// xap_serve_limits_journal_start turns the journal on for runtime `id`'s
// limiter when the runtime is journal-bound (an unbound runtime journals
// nothing; its limiter still counts refusals).
fn xap_serve_limits_journal_start(id int, rt &XapRuntime, lim &cxnet.InboundLimiter) {
	xap_serve_limits_start(id, rt, lim, 0)
}

// xap_serve_limits_start turns on, for runtime `id`'s limiter, the refusal
// journal (a journal-bound runtime) and, with `share_ms` > 0, the consumption
// shared across the nodes on the same journal stream every `share_ms`
// (callers refuse sharing on an unbound runtime before boot).
fn xap_serve_limits_start(id int, rt &XapRuntime, lim &cxnet.InboundLimiter, share_ms i64) {
	if !rt.has_journal_bind || lim == unsafe { nil } || id in xap_serve_limit_journals {
		return
	}
	mut j := xap_limits_journal_new(rt, lim, share_ms)
	xap_serve_limit_journals[id] = j
	spawn xap_limits_journal_loop(mut j, code.cap_thread_carry())
}

// xap_limits_journal_new wires a limiter to its journal (the refusal sink, and
// the share counting when `share_ms` > 0) without starting the drain thread.
fn xap_limits_journal_new(rt &XapRuntime, lim &cxnet.InboundLimiter, share_ms i64) &XapLimitJournal {
	mut j := &XapLimitJournal{
		mu:      sync.new_mutex()
		rt:      rt
		lim:     lim
		journal: true
		share:   share_ms > 0
		sync_ms: if share_ms > 0 { share_ms } else { 1000 }
		node:    xap_limits_node_id()
		fp:      lim.fingerprint()
	}
	mut ml := unsafe { lim }
	ml.set_refusal_sink(xap_limit_refusal_sink, voidptr(j))
	if j.share {
		ml.share_on()
	}
	return j
}

// xap_limits_node_id names this node on the share stream: the pid and a
// random suffix, so two processes (or two runtimes in one) never read their
// own records as another node's.
fn xap_limits_node_id() string {
	return '${os.getpid()}-${rand.u64().hex()}'
}

// xap_limits_share_ms reads `limits-share: {sync: <duration>}` (default 1s,
// 50ms..60s); 0 when absent.
fn xap_limits_share_ms(opts cx.Node) !i64 {
	sn := map_get_node(opts, 'limits-share') or { return 0 }
	if !sn.is_map_node() {
		return error('limits-share: expects {sync: <duration>} (e.g. {sync: 1s})')
	}
	for k in xap_map_key_images(sn) {
		if k != 'sync' {
			return error('limits-share: takes sync: only (got `${k}:`)')
		}
	}
	txt := xap_map_get_str(sn, 'sync')
	if txt == '' {
		return 1000
	}
	ns := cxnet.inbound_duration_of(txt) or {
		return error('limits-share: sync: must be a duration like 500ms or 1s (got `${txt}`)')
	}
	ms := ns / 1_000_000
	if ms < 50 || ms > 60_000 {
		return error('limits-share: sync: is 50ms..60s (got `${txt}`)')
	}
	return ms
}

// xap_http_limits_attach — a [?http-service]'s `[limits-journal url= stream=
// share=]` (http.md §14.4, cx-platform-xap#27), installed in net as its
// limits-journal hook: the journal is opened as a runtime's binding is
// (xap_open_journal_bind; the tenant is tenant=, else the service's name), and the same
// machinery a serve's limits: uses records the refusal episodes on
// `<stream>.limits` — authority `http:limits` — and, with share_ms > 0,
// exchanges the buckets' consumption on `<stream>.limits-share`.
fn xap_http_limits_attach(lim &cxnet.InboundLimiter, spec cxnet.LimitsJournalSpec, service string) ! {
	if lim == unsafe { nil } {
		return error('has no [limit] to journal')
	}
	jv := xap_map_node(['url', 'stream'], [bus_str(spec.url), bus_str(spec.stream)])
	tenant := if spec.tenant != '' { spec.tenant } else { service }
	jb := xap_open_journal_bind(jv, tenant) or { return error('journal binding: ${err.msg()}') }
	mut rt := &XapRuntime{
		tenant:             tenant
		journal_fab:        jb.fab
		journal_stream:     jb.stream
		journal_tenant:     jb.tenant
		journal_remote:     jb.remote
		has_journal_bind:   true
		journal_handle:     jb.jrn
		has_journal_handle: jb.has_jrn
	}
	mut j := xap_limits_journal_new(rt, lim, spec.share_ms)
	j.authority = 'http:limits'
	xap_http_limit_journals << j
	spawn xap_limits_journal_loop(mut j, code.cap_thread_carry())
}

__global (
	// rooted here: the drain threads and the limiters' sink arguments point at them
	xap_http_limit_journals []&XapLimitJournal
)
