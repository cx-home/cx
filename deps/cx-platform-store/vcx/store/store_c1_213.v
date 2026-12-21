@[has_globals]
module store

import os

// store_c1_213.v — https://github.com/cx-home/cx-platform-store/issues/213 C1 (DESIGN-213, piece P5):
// one head read an append, and the alias key strings kept on the open stream.
// The meter (tests): head refreshes read and alias key strings joined while it is on.

__global g_213c1_meter = false
__global g_213c1_refresh = u64(0)
__global g_213c1_join = u64(0)

// c1_join — one alias key string built on the heap (counted only under the meter)
@[inline]
fn c1_join() {
	if g_213c1_meter {
		g_213c1_join++
	}
}

// c1_refresh — one head refresh that reads the store (counted only under the meter)
@[inline]
fn c1_refresh() {
	if g_213c1_meter {
		g_213c1_refresh++
	}
}

__global g_213c1_sw = int(0) // 0 unread, 1 on, 2 off

// c1_on — C1 is on unless CX_STORE_213_C1=0 (the A/B read's off arm)
fn c1_on() bool {
	if g_213c1_sw == 0 {
		g_213c1_sw = if os.getenv('CX_STORE_213_C1') == '0' { 2 } else { 1 }
	}
	return g_213c1_sw == 1
}

// JrnKeys — a stream's alias key strings, joined at its first append on this handle and kept
// with its state (the tenant and the stream name never change on a handle)
struct JrnKeys {
mut:
	halias string // jrn_head_alias_s
	dalias string // live_adapter_decl_alias of the stream ('' for the default stream)
	// the head-seen memo a laned commit leaves (jrn_run_seen_put): the head alias's doc
	// `seen_d` was covered while the handle's head was `seen_h` — the map entry's
	// `<doc>|<head>` held as its two strings (read and written under the handle's smu)
	seen_d string
	seen_h string
}

// jrn_keys_seen_set — a laned commit's head-seen pair, kept on the stream
fn jrn_keys_seen_set(mut j Journal, stream string, dhash string, head string) {
	mut k := jrn_keys(mut j, stream)
	if j.jmu == unsafe { nil } {
		k.seen_d = dhash
		k.seen_h = head
		return
	}
	mut mu := j.jmu.smu
	mu.@lock()
	k.seen_d = dhash
	k.seen_h = head
	mu.unlock()
}

// jrn_keys_seen_is — whether the stream's kept pair `k` says doc `dhash` was covered at head `cached`
fn jrn_keys_seen_is(j &Journal, k &JrnKeys, dhash string, cached string) bool {
	if j.jmu == unsafe { nil } {
		return k.seen_d == dhash && k.seen_h == cached
	}
	mut mu := j.jmu.smu
	mu.@lock()
	r := k.seen_d == dhash && k.seen_h == cached
	mu.unlock()
	return r
}

// jrn_keys — `stream`'s kept keys on this handle, joined on the first ask
fn jrn_keys(mut j Journal, stream string) &JrnKeys {
	mut k := if jrn_is_default(stream) {
		unsafe { &j.def_keys }
	} else {
		unsafe { &jrn_named_state(mut j, stream).keys }
	}
	if k.halias == '' {
		k.dalias = live_adapter_decl_alias(j.tenant, if jrn_is_default(stream) {
			''
		} else {
			stream
		})
		k.halias = jrn_head_alias_s(j.tenant, stream)
	}
	return k
}

// jrn_seen_is — jrn_seen_get(j, alias) == dhash + '|' + cached, with no string joined
fn jrn_seen_is(j &Journal, alias string, dhash string, cached string) bool {
	v := jrn_seen_get(j, alias)
	if v.len != dhash.len + 1 + cached.len || v[dhash.len] != `|` {
		return false
	}
	return v.starts_with(dhash) && v.ends_with(cached)
}
