@[has_globals]
module code

// cx pivots [join] (cx-core-code#251): the walker's hash of a join's source.
import cx
import sync

// JoinHash is a [join]'s source hashed by its side of an equality condition (cx-core-code#251):
// the items whose key is an int or a text, by kind and value. `src` and `on` hold the source and
// the on-condition alive, so their addresses — in the cache key — are not reused while the entry
// stands.
struct JoinHash {
mut:
	src   cx.Node
	on    cx.ProgramNode
	kind  cx.ScalarType
	ok    bool // every item's key is a scalar of `kind`; otherwise the walk scans
	items map[string][]cx.Node
}

__global g_join_hash_mu = sync.new_mutex()
__global g_join_hashes = map[string]&JoinHash{}
// cx-core-code#326: the table lives for a walk. g_join_walks counts the [join] comprehensions
// running (eval_for_comp / _discarded / _streamed); when the last returns the table is cleared,
// so no source is held between statements — a server that reads a fresh source per statement
// (cx-platform-store#93's Postgres listener) kept up to 64 of them alive (RSS 246 -> 1,124 MB
// over five psql sessions at 100,000 orders). A [join] reached outside a counted walk is still
// held for the rest of it, bounded by 64 entries and g_join_hash_max_items items.
// g_join_hash_builds counts the hashes built (the tests read it).
__global g_join_walks = 0
__global g_join_hash_items = 0
__global g_join_hash_max_items = 524288
__global g_join_hash_builds = u64(0)

// join_walk_enter / join_walk_leave bracket a [join] comprehension's walk (cx-core-code#326)
fn join_walk_enter() {
	g_join_hash_mu.lock()
	g_join_walks++
	g_join_hash_mu.unlock()
}

fn join_walk_leave() {
	g_join_hash_mu.lock()
	g_join_walks--
	if g_join_walks <= 0 {
		g_join_walks = 0
		if g_join_hashes.len > 0 {
			g_join_hashes = map[string]&JoinHash{}
		}
		g_join_hash_items = 0
	}
	g_join_hash_mu.unlock()
}

// join_hash_held answers the sources the table holds and their items (the tests read it)
fn join_hash_held() (int, int) {
	g_join_hash_mu.lock()
	n, items := g_join_hashes.len, g_join_hash_items
	g_join_hash_mu.unlock()
	return n, items
}

// join_on_key is the on-condition's own storage (its items array), which the program tree holds
// while the condition stands; join_eq_sides answers only such a condition (cx-core-code#326:
// another statement over the same source value, its [join] at the same place with another build
// side, is another key)
fn join_on_key(cond cx.ProgramNode) u64 {
	if cond is cx.ProgramLiteral {
		return u64(cond.items().data)
	}
	return 0
}

// join_reads_only: the build side reads no name but the join's own (cx-core-code#326) — its keys
// are then the same at every row of the walk and one hash serves them all. A form that may read
// another name (another binding, a computed or filtered step, a nested comprehension) is not.
fn join_reads_only(n cx.ProgramNode, name string) bool {
	match n {
		cx.ProgramBinding {
			return n.name == name && n.path().all(it.computed_name == '' && it.predicates.len == 0)
		}
		cx.ProgramCall {
			return n.args().all(join_reads_only(it, name))
		}
		cx.ProgramLiteral {
			return n.items().all(join_reads_only(it, name))
				&& n.attrs().all(join_reads_only(it.value, name))
		}
		else {
			return false
		}
	}
}

fn join_key_image(k cx.Node) ?(cx.ScalarType, string) {
	v := meta_unwrap(k)
	if v.is_scalar_node() && v.scalar_kind() in [.int_type, .string_type] {
		return v.scalar_kind(), xpath_string_value(v)
	}
	return none
}

// join_hash_of answers the source's hash for the build side `bside`, built once per source
// value and on-condition (by address, under a lock — par workers share the table) and kept for
// the rest of the walk; the table holds at most 64 sources.
fn join_hash_of(c cx.ProgramForClause, source_val cx.Node, cond cx.ProgramNode, bside cx.ProgramNode, mut env MatchEnv) !&JoinHash {
	key := '${c.pos.offset}:${c.pos.line}:${c.pos.col}:${u64(voidptr(source_val.element()))}:${join_on_key(cond)}'
	g_join_hash_mu.lock()
	if h := g_join_hashes[key] {
		g_join_hash_mu.unlock()
		return h
	}
	g_join_hash_mu.unlock()
	mut h := &JoinHash{
		src: source_val
		on:  cond
		ok:  true
	}
	mut first := true
	mut n_items := 0
	for item in iterate(source_val) {
		n_items++
		mut next := env.clone_frame_sharing_closures()
		next.bind_set(c.bind, item)
		kv := eval_node(bside, mut next)!
		kk, img := join_key_image(kv) or {
			h.ok = false
			break
		}
		if first {
			h.kind = kk
			first = false
		} else if kk != h.kind {
			h.ok = false
			break
		}
		unsafe {
			h.items[img] << item
		}
	}
	if !h.ok {
		h.items = map[string][]cx.Node{}
	}
	g_join_hash_mu.lock()
	g_join_hash_builds++
	if g_join_hashes.len >= 64
		|| (g_join_hashes.len > 0 && g_join_hash_items + n_items > g_join_hash_max_items) {
		g_join_hashes = map[string]&JoinHash{}
		g_join_hash_items = 0
	}
	g_join_hash_items += n_items
	g_join_hashes[key] = h
	g_join_hash_mu.unlock()
	return h
}
