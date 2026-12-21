@[has_globals]
module code

import cx
import sync

// no_callable_tail.v — the E_NO_CALLABLE refusal's tail, once per name and
// closure table (cx-core-code#233).
//
// The refusal names the missing import (missing_import_hint) and the closest
// callable (#1058 T1.5, cx.suggestion_suffix). Both read only the KEY SETS of
// the two tables a miss is resolved against, env.closures and
// env.scope.closures, and both walk every key: an edit-distance scan of the
// whole table. A loop whose items build that refusal (an [?or-default]
// fallback, a collected miss) paid the scan per item — 20,000 misses over
// 5,000 defs ran past a minute. The tail is now kept per name with the
// identity of the two tables it was read against, and a miss against the
// same tables reads it back: O(1) in the number of defs.
//
// A table's identity is its key storage plus its counts. A closures table is
// only ever grown in place (a key written, never deleted: no site deletes or
// clears a closures table) or replaced whole (Scope.closures_put_all, the
// clone-on-write paths), so the storage pointer with the number of slots used,
// the deleted count and the length names one key set exactly. The cache entry
// holds the storage pointer, so the collector cannot free that storage and
// hand its address to another table while the entry lives.

// DenseArrayMirror / MapMirror mirror builtin DenseArray / map field for field
// (vlib/builtin/map.v), to read the key storage a map header points at;
// no_callable_tail_test.v holds the layout to the real header.
struct DenseArrayMirror {
	key_bytes   int
	value_bytes int
	cap         int
	len         int
	deletes     u32
	all_deleted voidptr
	keys        voidptr
	values      voidptr
}

struct MapMirror {
	key_bytes       int
	value_bytes     int
	even_index      u32
	cached_hashbits u8
	shift           u8
	key_values      DenseArrayMirror
	metas           voidptr
	extra_metas     u32
	has_string_keys bool
	hash_fn         voidptr
	key_eq_fn       voidptr
	clone_fn        voidptr
	free_fn         voidptr
	len             int
}

// ClosureTableId names one closures table's key set (see above).
struct ClosureTableId {
	keys    voidptr
	used    int
	deletes u32
	len     int
}

fn closure_table_id(m &map[string]&Closure) ClosureTableId {
	mm := unsafe { &MapMirror(voidptr(m)) }
	return ClosureTableId{
		keys:    mm.key_values.keys
		used:    mm.key_values.len
		deletes: mm.key_values.deletes
		len:     mm.len
	}
}

fn (a ClosureTableId) same(b ClosureTableId) bool {
	return a.keys == b.keys && a.used == b.used && a.deletes == b.deletes && a.len == b.len
}

struct NoCallableTail {
	env_t   ClosureTableId
	scope_t ClosureTableId
	tail    string
}

// no_callable_tails_max bounds the cache (each entry keeps its tables' key
// storage reachable); past it the cache starts over
const no_callable_tails_max = 256

const no_callable_tail_mu = sync.new_mutex()

__global (
	g_no_callable_tails map[string]NoCallableTail
)

// no_callable_tail answers missing_import_hint + the suggestion suffix for a
// failed call head `name` under `env`, computed once per name and table pair.
fn no_callable_tail(name string, env &MatchEnv) string {
	et := closure_table_id(unsafe { &env.closures })
	st := if env.scope != unsafe { nil } {
		closure_table_id(unsafe { &env.scope.closures })
	} else {
		ClosureTableId{}
	}
	no_callable_tail_mu.lock()
	if e := g_no_callable_tails[name] {
		if e.env_t.same(et) && e.scope_t.same(st) {
			no_callable_tail_mu.unlock()
			return e.tail
		}
	}
	no_callable_tail_mu.unlock()
	tail := missing_import_hint(name, *env) +
		cx.suggestion_suffix(name, callable_suggestion_candidates(name, *env), '', '')
	no_callable_tail_mu.lock()
	if g_no_callable_tails.len >= no_callable_tails_max && name !in g_no_callable_tails {
		g_no_callable_tails.clear()
	}
	g_no_callable_tails[name] = NoCallableTail{
		env_t:   et
		scope_t: st
		tail:    tail
	}
	no_callable_tail_mu.unlock()
	return tail
}
