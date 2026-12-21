@[has_globals]
module store

// cx-private#2037 LEVERS P7X — the switches, each read once (default off
// since the landing defaults: the landing env runs them =0, the base
// behaviour exactly; =1 on):
//   CX_2037_ONETAKE (S-B): an append takes the store's write lock once — the
//     first touch's peek and the speculation's head read make no take of it;
//   CX_2037_ULMEMO (C4): the cold-stack answers the append's hold asks are read
//     off the lock first and kept in the store's cold memo.
// Tests set g_2037_onetake / g_2037_ulmemo (1 on, 2 off, 0 = read the env).
import os

__global (
	g_2037_onetake int
	g_2037_ulmemo  int
)

fn jrn_onetake_on() bool {
	if g_2037_onetake == 0 {
		g_2037_onetake = if os.getenv('CX_2037_ONETAKE') == '1' { 1 } else { 2 }
	}
	return g_2037_onetake == 1
}

fn store_ulmemo_on() bool {
	if g_2037_ulmemo == 0 {
		g_2037_ulmemo = if os.getenv('CX_2037_ULMEMO') == '1' { 1 } else { 2 }
	}
	return g_2037_ulmemo == 1
}

// ColdPre — P7X C4: answers an append's hold would ask of the store's cold
// stacks, read beforehand with no lock held — on the refs stack `st` (an
// alias's live target, '' for none; doc keys with no live record) and on the
// lineage stack `lst` (streams' sealed heads). store_cold_pre_keep leaves them
// in the store's ColdMemo / LinMemo, so the hold walks no level for them. A
// stack is never changed, only replaced, and a memo answers only while its
// stack is the store's; what the store holds above the stack is asked first.
struct ColdPre {
mut:
	st      &ColdStack = unsafe { nil }
	names   []string
	targets []string
	nodocs  []string
	lst     &LinStack = unsafe { nil }
	lkeys   []string
	lheads  []i64
}

// alias — the live target of `name` on the refs stack ('' none). With no lock.
fn (mut p ColdPre) alias(name string) {
	p.names << name
	p.targets << (p.st.alias_value(name) or { '' })
}

// doc — whether `key` has a live record on the refs stack; only an absent
// answer is kept (a present doc's root is not read here). With no lock.
fn (mut p ColdPre) doc(key string) {
	if key != '' && !p.st.doc_has(key) {
		p.nodocs << key
	}
}

// lin — the sealed head of lineage stream `key`. With no lock.
fn (mut p ColdPre) lin(key string) {
	p.lkeys << key
	p.lheads << p.lst.head(key)
}

// cold_pre_refs registers a read of `ms`'s refs stack with no lock held (as
// jrn_first_touch_warm's): false = none to read, or a close under way. The
// caller owes cold_free_read_exit when true.
fn cold_pre_refs(ms &MemStore, mut p ColdPre) bool {
	if ms.col != unsafe { nil } || ms.cold == unsafe { nil } || !cold_free_read_enter() {
		return false
	}
	p.st = ms.cold
	if p.st == unsafe { nil } {
		cold_free_read_exit()
		return false
	}
	return true
}

// store_cold_pre_keep — under the store's write lock: what `p` read is kept,
// for the stack it was read on, if that stack is still the store's.
fn store_cold_pre_keep(mut ms MemStore, p &ColdPre) {
	if p.st != unsafe { nil } && voidptr(ms.cold) == voidptr(p.st) {
		for i, n in p.names {
			t := p.targets[i]
			if t != '' {
				store_cold_memo_put(mut ms, p.st, n, t, []u8{}, false)
			} else {
				store_cold_memo_absent(mut ms, p.st, n, '')
			}
		}
		for d in p.nodocs {
			store_cold_memo_absent(mut ms, p.st, '', d)
		}
	}
	if p.lst != unsafe { nil } {
		for i, k in p.lkeys {
			store_lin_memo_put(mut ms, p.lst, k, p.lheads[i])
		}
	}
}

// jrn_spec_head_free — P7X S-B: jrn_spec_head with no take of the store's
// op-lock, for a caller that holds the handle's jmu. The head is the handle's
// for a loaded stream (and the default one), else the one the first touch
// decoded off the locks; false = neither (the caller takes the lock as
// before). No refresh: the hold re-reads the durable head and a head moved by
// a sibling handle is the speculation's miss. The lineage stack is registered
// for the read off the lock before it is read, as a first touch's refs stack.
fn jrn_spec_head_free(mut j Journal, ms &MemStore, stream string, pre JrnPreHead) (JrnSpecHead, bool) {
	mut cur_seq := 0
	mut cur_hash := ''
	if jrn_is_default(stream) {
		cur_seq = j.head_seq
		cur_hash = j.head_hash
	} else if st := jrn_named_peek(j, stream) {
		cur_seq = st.head_seq
		cur_hash = st.head_hash
	} else if pre.ok {
		cur_seq = pre.seq
		cur_hash = pre.hash
	} else {
		return JrnSpecHead{}, false
	}
	seq := cur_seq + 1
	mut lst := unsafe { &LinStack(nil) }
	mut lin_read := false
	if ms.op_lock != unsafe { nil } && ms.lin_cold != unsafe { nil } && cold_free_read_enter() {
		lst = ms.lin_cold
		if lst != unsafe { nil } {
			lin_read = true
		} else {
			cold_free_read_exit()
		}
	}
	return JrnSpecHead{
		cur_seq:  cur_seq
		cur_hash: cur_hash
		ekey:     store_feed_stream_key('aliases', jrn_entry_alias_s(j.tenant, stream, seq))
		hkey:     store_feed_stream_key('aliases', jrn_head_alias_s(j.tenant, stream))
		lst:      lst
		lin_read: lin_read
	}, true
}
