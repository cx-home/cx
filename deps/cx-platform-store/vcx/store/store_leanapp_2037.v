@[has_globals]
module store

import code { cap_guard, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic

// cx-private#2037 P22X (W2 memory, switch CX_2037_LEANAPP, on unless =0: the landing default): the bytes an
// append allocates. W2 allocated 62-81 KB an append and the collector commits ~4 x the
// marked bytes; the first touch's warm read was 14.9 KB of it, 11.0 KB of that in
// jrn_pre_head, which decoded the head entry, rendered it to text and parsed the text
// again only to read the entry's seq and hash.

__global g_2037_leanapp = int(0) // 0 unread, 1 on, 2 off

// the first touch's allocation meter, for tests: bytes the calling thread allocated in
// jrn_first_touch_warm on the path that reads a head, and in its jrn_pre_head
__global g_jrn_ft_meter = false
__global g_jrn_ft_bytes = u64(0)
__global g_jrn_ft_n = u64(0)
__global g_jrn_ph_bytes = u64(0)
__global g_jrn_ph_n = u64(0)

fn leanapp_on() bool {
	if g_2037_leanapp == 0 {
		g_2037_leanapp = if os.getenv('CX_2037_LEANAPP') != '0' { 1 } else { 2 }
	}
	return g_2037_leanapp == 1
}

fn jrn_ft_meter_add(total &u64, n &u64, since u64) {
	stdatomic.add_u64(total, int(gc_thread_allocated() - since))
	stdatomic.add_u64(n, 1)
}

// tests: with g_jrn_ph_verify set, jrn_pre_head under the switch also reads the head the
// render + parse way and counts the heads compared and those that differ
__global g_jrn_ph_verify = false
__global g_jrn_ph_checked = u64(0)
__global g_jrn_ph_mismatch = u64(0)

// jrn_pre_head_lean reads the head entry's seq and hash off the decoded element itself:
// the two attributes the render + parse round trip read back, with no text made.
fn jrn_pre_head_lean(n cx.Node) (int, string) {
	if !n.is_element() {
		return 0, ''
	}
	e := n.element()
	return jrn_entry_attr(*e, 'seq').int(), jrn_entry_attr(*e, 'hash')
}

// jrn_pre_head_rendered — today's read: render the element, parse the text, read the two
fn jrn_pre_head_rendered(n cx.Node) (int, string) {
	e := jrn_parse_entry(render_canonical(n)) or { return 0, '' }
	return jrn_entry_attr(e, 'seq').int(), jrn_entry_attr(e, 'hash')
}

// P22X step 2 READ (tests): the bytes the calling thread allocates by sub-site of an
// append's speculation (jrn_spec_rest, sites 0-6, calls in 7) and of the leader's flush
// (store_cxpack_flush_at, sites 8-15, flushes in 16). Off unless a test sets
// g_lap_meter (and g_lap_acc to 24 counters first).
__global g_lap_meter = false
__global g_lap_acc = []u64{}

@[inline]
fn lap_t0() u64 {
	return if g_lap_meter { gc_thread_allocated() } else { u64(0) }
}

fn lap_at(mut t []u64, k int) {
	if !g_lap_meter || g_lap_acc.len < 24 || t.len == 0 {
		return
	}
	now := gc_thread_allocated()
	stdatomic.add_u64(unsafe { &g_lap_acc[k] }, int(now - t[0]))
	t[0] = now
}

fn lap_mark() []u64 {
	if !g_lap_meter || g_lap_acc.len < 24 {
		return []u64{}
	}
	return [gc_thread_allocated()]
}

fn lap_count(k int) {
	if g_lap_meter && g_lap_acc.len >= 24 {
		stdatomic.add_u64(unsafe { &g_lap_acc[k] }, 1)
	}
}

// jrn_lean_hash_entry (P22X step 2, CX_2037_LEANAPP=1) — the chain hash and the [entry]
// from ONE attribute list: the [entry-canonical] node the hash is taken of holds the
// entry's first eight attributes in the entry's order (jrn_canonical_node /
// jrn_build_entry), so the entry is that list with the hash added in place (its capacity
// kept for it), not eight values made again. The default hash algorithm only; none for
// any other, or a node the node lane does not hash (the caller takes today's path).
fn jrn_lean_hash_entry(algo string, seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, payload_addr string) ?(string, cx.Node) {
	h, e, _ := jrn_lean_hash_entry_t(algo, seq, tenant, stream, actor, authority, ts, prev_hash,
		payload_addr)?
	return h, e
}

// jrn_lean_hash_entry_t (cx-private#2037 P31X S2) — jrn_lean_hash_entry and the entry's
// strict-canonical text, written from the [entry-canonical] text the chain hash was taken
// of (lap_entry_text): the entry is that element renamed with the hash attribute added
// last, and the emitter writes an attribute-only element as `[name a=v …]` with each
// attribute's spelling its own. '' when the text cannot be written so (the caller takes
// the general prep, lap_doc_prep).
fn jrn_lean_hash_entry_t(algo string, seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, payload_addr string) ?(string, cx.Node, string) {
	if algo != cx.cx_default_hash_algo {
		return none
	}
	mut attrs := []cx.Attribute{cap: 9}
	attrs << jrn_seq_attr(seq)
	attrs << cx.Attribute{
		name:  'tenant'
		value: cx.sv_of(tenant)
	}
	if !jrn_is_default(stream) {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	attrs << cx.Attribute{
		name:  'actor'
		value: cx.sv_of(actor)
	}
	attrs << cx.Attribute{
		name:  'authority'
		value: cx.sv_of(authority)
	}
	attrs << cx.Attribute{
		name:  'ts'
		value: cx.sv_of(ts)
	}
	attrs << cx.Attribute{
		name:  'prev-hash'
		value: cx.sv_of(prev_hash)
	}
	attrs << cx.Attribute{
		name:  'payload'
		value: cx.sv_of(payload_addr)
	}
	h, ctext := lap_node_hash_text(cx.mk_element(cx.Element{
		name:  'entry-canonical'
		attrs: attrs
	})) or { return none }
	// the canonical node keeps its own length (8 or 7): the hash lands past it
	hattr := cx.Attribute{
		name:  'hash'
		value: cx.sv_of(h)
	}
	attrs << hattr
	return h, cx.mk_element(cx.Element{
		name:  'entry'
		attrs: attrs
	}), lap_entry_text(ctext, hattr)
}

const lap_ec_head = '[entry-canonical'

// lap_entry_text (P31X S2) — the [entry]'s strict-canonical bytes from its
// [entry-canonical]'s (`ctext`, as cx_node_hash_doc wrote them: `[entry-canonical
// a=v …]` and the one trailing LF): the same attributes in the same order under
// the name `entry`, then `hattr` as the emitter spells it alone. '' for a text of
// any other shape. store_p31x_2037_test.v: equal to cx_node_hash_doc's bytes of
// the entry over generated entries.
fn lap_entry_text(ctext string, hattr cx.Attribute) string {
	if ctext.len < lap_ec_head.len + 2 || !ctext.starts_with(lap_ec_head)
		|| ctext[ctext.len - 2] != `]` || ctext[ctext.len - 1] != `\n` {
		return ''
	}
	body := ctext[lap_ec_head.len..ctext.len - 2]
	if body.len > 0 && body[0] != ` ` {
		return ''
	}
	if body.index_u8(`\n`) >= 0 || body.index_u8(`[`) >= 0 {
		return ''
	}
	h := hattr.value.string_value()
	pre, post := lap_hash_spelling(h)
	mut sp := ''
	if pre == '' {
		// the hash attribute's own spelling: an element holding it alone, `[e hash=…]`
		one := cx.cx_emit_node_str(cx.mk_element(cx.Element{
			name:  'e'
			attrs: [hattr]
		}), false)
		if one.len < 5 || !one.starts_with('[e ') || one[one.len - 1] != `]` {
			return ''
		}
		sp = one[2..one.len - 1] // ` hash=…`
	}
	// the text in ONE pointer-free allocation of its own length (no builder and copy)
	n := 6 + body.len + (if pre == '' { sp.len } else { pre.len + h.len + post.len }) + 2
	unsafe {
		mut buf := malloc_noscan(n + 1)
		vmemcpy(buf, c'[entry', 6)
		mut at := 6
		vmemcpy(buf + at, body.str, body.len)
		at += body.len
		if pre == '' {
			vmemcpy(buf + at, sp.str, sp.len)
			at += sp.len
		} else {
			vmemcpy(buf + at, pre.str, pre.len)
			at += pre.len
			vmemcpy(buf + at, h.str, h.len)
			at += h.len
			vmemcpy(buf + at, post.str, post.len)
			at += post.len
		}
		buf[at] = `]`
		buf[at + 1] = `\n`
		buf[n] = 0
		return tos(buf, n)
	}
}


// P31X S4: the spelling of a default-algorithm address as the hash attribute,
// read once (lap_hash_spelling): ` hash=` and the emitter's quote around the
// address, the same for every address of that form
__global g_lap_hsp_pre = ''
__global g_lap_hsp_post = ''
__global g_lap_hsp_read = u64(0)

// lap_address_form — `h` is `sha2-256:` (the default tag) and 64 lowercase hex
// digits: the one form whose attribute spelling lap_hash_spelling keeps
fn lap_address_form(h string) bool {
	tag := cx.cx_default_hash_algo
	if h.len != tag.len + 65 || !h.starts_with(tag) || h[tag.len] != `:` {
		return false
	}
	for i in tag.len + 1 .. h.len {
		c := h[i]
		if !((c >= `0` && c <= `9`) || (c >= `a` && c <= `f`)) {
			return false
		}
	}
	return true
}

// lap_hash_spelling — (before, after) such that the emitter spells the attribute
// `hash=<h>` as before + h + after; ('', '') for an `h` not of the address form
// (the caller emits it then)
fn lap_hash_spelling(h string) (string, string) {
	if !lap_address_form(h) {
		return '', ''
	}
	if stdatomic.load_u64(&g_lap_hsp_read) == 0 {
		probe := cx.cx_default_hash_algo + ':' + '0123456789abcdef'.repeat(4)
		one := cx.cx_emit_node_str(cx.mk_element(cx.Element{
			name:  'e'
			attrs: [cx.Attribute{
				name:  'hash'
				value: cx.sv_of(probe)
			}]
		}), false)
		i := one.index(probe) or { -1 }
		if i < 2 || !one.starts_with('[e ') || one[one.len - 1] != `]`
			|| one.count(probe) != 1 {
			return '', ''
		}
		pre := one[2..i]
		post := one[i + probe.len..one.len - 1]
		// one writer publishes (0 -> 1 -> 2); a reader sees 2 only after both are set
		mut want := u64(0)
		if C.atomic_compare_exchange_strong_u64(voidptr(&g_lap_hsp_read), voidptr(&want), 1) {
			g_lap_hsp_pre = pre
			g_lap_hsp_post = post
			stdatomic.store_u64(&g_lap_hsp_read, 2)
		}
		return pre, post
	}
	if stdatomic.load_u64(&g_lap_hsp_read) != 2 {
		return '', ''
	}
	return g_lap_hsp_pre, g_lap_hsp_post
}

// lap_text_addr (P31X S2) — the Tier-1 address of strict-canonical bytes under the
// default algorithm (cx_node_hash_doc's: the tag, a colon, the SHA-256 hex)
fn lap_text_addr(text string) string {
	// P31X S4: the CPU's SHA rounds (cxstore.sha256_tag_address; the same digest)
	return cxstore.sha256_tag_address(cx.cx_default_hash_algo, unsafe { text.str.vbytes(text.len) })
}

// lap_entry_prep (P31X S2) — lap_doc_prep of the [entry] whose strict-canonical
// bytes are `text` (lap_entry_text): the PutPrep store_put_prep_doc answers for a
// node in the node lane, with no exactness walk, no emission and no hash state of
// its own — the address is one SHA-256 of `text`. The entry is attributes only,
// so its textual copy is itself (store_node_textual answers none).
fn lap_entry_prep(ms &MemStore, entry cx.Node, text string) PutPrep {
	if ms.read_only || store_remote_active(ms) {
		return PutPrep{}
	}
	addr := lap_text_addr(text)
	if store_objgraph_active(ms) && ms.model != 'document' {
		return PutPrep{
			ok:        true
			canonical: text
			hash:      addr
			elems:     [entry]
			parsed:    true
		}
	}
	if ms.col != unsafe { nil } {
		return PutPrep{
			ok:        true
			canonical: text
			hash:      addr
			elems:     [entry]
			parsed:    true
		}
	}
	return PutPrep{
		ok:        true
		canonical: text
		hash:      addr
	}
}

// P22X step 2 (b), CX_2037_LEANAPP=1: the chain hash and the entry's prep each took the node
// lane's hash with no scratch (cx_node_hash_doc: a text builder and its copy, a SHA-256
// state and its checksum, the address — 2.4 + 2.7 KB an append in the read). A small pool
// of cx.NodeHashScratch (cx-platform-store#99's, byte-identical answers) serves them: a
// slot is taken by the fetch-add that answers 0 and given back by a sub; no free slot in
// eight tries, or the pool not made yet, takes today's path. The hashes are copied out of
// the scratch's shared block (they live on in the store's maps and heads; a block is
// garbage once its transient texts are), the texts are not.
const lap_nh_slots = 64

@[heap]
struct LapNh {
mut:
	busy u64
	sc   &cx.NodeHashScratch = unsafe { nil }
}

__global g_lap_nh = []&LapNh{}
__global g_lap_nh_claim = u64(0)
__global g_lap_nh_ready = u64(0)

fn lap_nh_take() &LapNh {
	if stdatomic.load_u64(&g_lap_nh_ready) == 0 {
		if C.atomic_fetch_add_u64(voidptr(&g_lap_nh_claim), 1) == 0 {
			// P22X W1: the slots without their scratches — a slot's is made at its
			// first take, so a pool serves as many writers as take at once
			mut a := []&LapNh{cap: lap_nh_slots}
			for _ in 0 .. lap_nh_slots {
				a << &LapNh{}
			}
			g_lap_nh = unsafe { a }
			stdatomic.store_u64(&g_lap_nh_ready, 1)
		}
		return unsafe { nil }
	}
	// P22X W1: the lowest free slot (one writer takes slot 0 every time; it was a
	// ring start, which walked one writer over all 64 scratches)
	for i in 0 .. lap_nh_slots {
		mut s := g_lap_nh[i]
		if stdatomic.load_u64(&s.busy) != 0 {
			continue
		}
		if C.atomic_fetch_add_u64(voidptr(&s.busy), 1) == 0 {
			if isnil(s.sc) {
				s.sc = cx.new_node_hash_scratch()
			}
			return s
		}
		C.atomic_fetch_sub_u64(voidptr(&s.busy), 1)
	}
	return unsafe { nil }
}

fn lap_nh_give(mut s LapNh) {
	C.atomic_fetch_sub_u64(voidptr(&s.busy), 1)
}

// lap_node_hash is store_node_hash(n) over a pooled scratch when one is free
fn lap_node_hash(n cx.Node) ?string {
	mut nh := lap_nh_take()
	if isnil(nh) {
		return store_node_hash(n)
	}
	defer {
		lap_nh_give(mut nh)
	}
	if !store_render_exact(n) {
		return none
	}
	h, _ := nh.sc.hash_doc(n) or { return none }
	return h.clone()
}

// lap_node_hash_text is store_node_hash_text(n) over a pooled scratch when one is
// free (P31X S2: the text too; it is carved from the scratch's block, which is never
// written again where an answer was carved, and is let go with the caller's use)
fn lap_node_hash_text(n cx.Node) ?(string, string) {
	mut nh := lap_nh_take()
	if isnil(nh) {
		return store_node_hash_text(n)
	}
	defer {
		lap_nh_give(mut nh)
	}
	if !store_render_exact(n) {
		return none
	}
	h, t := nh.sc.hash_doc(n) or { return none }
	return h.clone(), t
}

// lap_doc_prep is store_put_prep(ms, 'store-put-doc', [store, doc]) over a pooled
// scratch when one is free (its hash copied out of the scratch's block)
fn lap_doc_prep(ms &MemStore, entry cx.Node) PutPrep {
	mut nh := lap_nh_take()
	if isnil(nh) {
		return store_put_prep_doc(ms, entry, []cx.Node{}, unsafe { nil })
	}
	p := store_put_prep_doc(ms, entry, []cx.Node{}, nh.sc)
	lap_nh_give(mut nh)
	if !p.ok {
		return p
	}
	return PutPrep{
		...p
		hash: p.hash.clone()
	}
}

// jrn_store_alias_local (P22X step 6, CX_2037_LEANAPP=1) — the journal's alias read of a
// LOCAL store, made directly: the store's op-lock, the capability re-check the builtin
// makes (store_stdlib_builtin_with) and store_alias, with no handle or name node, no
// argument list, no PutPrep copy and no result node. The answer: (target, 1) found,
// ('', 2) absent, ('', 3, fault) refused, and ('', 0) for any store the builtin treats
// otherwise (closed, placed, remote, lazy names, no op-lock, a single-owner store another
// thread holds): the caller takes the builtin then, and its answer.
fn jrn_store_alias_local(store_id int, name string) (string, int, ?cx.Node) {
	mut ms := store_lookup(store_id) or { return '', 0, none }
	if ms.placed || ms.op_lock == unsafe { nil } || store_remote_active(ms)
		|| ms.names_lazy_order.len > 0 || store_id_closed(store_id) {
		return '', 0, none
	}
	reqcap := store_op_host_cap('store-get-alias', ms)
	if reqcap != '' {
		res := if ms.alias_res != '' { ms.alias_res } else { 'store store-get-alias on ${ms.url}' }
		if d := cap_guard(reqcap, res) {
			return '', 3, d
		}
	}
	if ms.open_count > 1 {
		store_lock_enter(mut ms)
	} else if !store_try_enter(mut ms) {
		if stdatomic.load_u64(&ms.fold_running) != 0 || ms.bg_flush != unsafe { nil } {
			store_lock_enter(mut ms)
		} else {
			return '', 0, none
		}
	}
	defer {
		store_lock_exit(mut ms)
	}
	if target := store_alias(ms, name) {
		return target, 1, none
	}
	return '', 2, none
}

// jrn_store_set_alias_local (cx-private#2037 P32X, with CX_2037_LEANAPP) — the journal's
// alias write to a LOCAL store, made directly: the gate, capability re-check and op-lock
// of jrn_store_alias_local, then the store-set-alias arm's own steps (target present,
// store_alias_set_local, the alias record appended) with no handle or argument nodes, no
// builtin dispatch and no result node (two writes an append: 3.8 % of a 1-writer
// append's thread). The answer: 1 written, 3 + fault refused (a capability denial or the
// append's persist fault), 0 for anything the builtin answers otherwise — a read-only
// or :linearizable-ref handle, a target not present, a computation/ name, an address
// not in the canonical sha2-256 shape —: the caller takes the builtin then, and its
// answer.
fn jrn_store_set_alias_local(store_id int, name string, hash string) (int, ?cx.Node) {
	mut ms := store_lookup(store_id) or { return 0, none }
	if ms.placed || ms.op_lock == unsafe { nil } || store_remote_active(ms)
		|| ms.names_lazy_order.len > 0 || store_id_closed(store_id) || !ms.is_open
		|| ms.read_only || name.starts_with('computation/') || !store_addr_sha256_shape(hash)
		|| store_floor_declared(ms, 'linearizable-ref') {
		return 0, none
	}
	reqcap := store_op_host_cap('store-set-alias', ms)
	if reqcap != '' {
		if d := cap_guard(reqcap, 'store store-set-alias on ${ms.url}') {
			return 3, d
		}
	}
	if ms.open_count > 1 {
		store_lock_enter(mut ms)
	} else if !store_try_enter(mut ms) {
		if stdatomic.load_u64(&ms.fold_running) != 0 || ms.bg_flush != unsafe { nil } {
			store_lock_enter(mut ms)
		} else {
			return 0, none
		}
	}
	defer {
		store_lock_exit(mut ms)
	}
	if !store_doc_present(ms, hash) {
		return 0, none
	}
	store_alias_set_local(mut ms, name, hash)
	// a cxpack store's appends write from its live graph, never from the record
	// text (store_append: only a file:// or local columnar store keeps it)
	rec := if ms.backend == 'cxpack' { '' } else { store_alias_record(name, hash) }
	store_append(mut ms, rec) or { return 3, store_persist_err(ms, err.msg()) }
	return 1, none
}

// store_addr_sha256_shape — `s` is `sha2-256:` and 64 lowercase hex digits: an address
// cx_parse_tagged_address takes (any other shape goes to it for its answer)
fn store_addr_sha256_shape(s string) bool {
	if s.len != 73 || !s.starts_with('sha2-256:') {
		return false
	}
	for i in 9 .. 73 {
		c := s[i]
		if !((c >= `0` && c <= `9`) || (c >= `a` && c <= `f`)) {
			return false
		}
	}
	return true
}
