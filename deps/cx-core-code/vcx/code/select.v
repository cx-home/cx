@[has_globals]
module code

import cx
import sync

// ── `cx select` engine seam (#462; spec/03-approved/misc/cli.md §3.8) ────────────────────
//
// select_path evaluates ONE CXPath value expression against a data document
// and reports the match set plus its cardinality — the engine half of
// `cx select 'PATH' [FILE]`. It routes through the SAME program evaluator
// (`eval`, `render`) the run surface uses, so path semantics (axes,
// predicates, the §6.2 terminal-attribute unwrap, document order) can never
// drift between `cx select` and an inline `$doc/…` read; the retired narrow
// CXPath ABI (`cx_select` / `cx_select_all`) stays retired.
//
// The count is derived from the VALUE SHAPE, not the rendered text: the path
// evaluator materializes multi-match / node-set results as a name-less
// wrapper element (`cx.mk_element(cx.Element{ name: '' })` — the same shape the multi-value
// program output uses), an empty match set as that wrapper with zero items,
// and single plain-chain matches as the node itself. Deriving the count from
// the rendering would mis-count matches that legitimately render empty (an
// empty text node).

// SelectResult carries the canonical-CX rendering of the match set (one
// match per line, document order) and the number of matched nodes.
pub struct SelectResult {
pub:
	rendered string
	count    int
}

// select_path parses `path_src` as a single CXPath value expression
// (spec/03-approved/core/code.md §5.5 — `$doc`-anchored, document-rooted `/…`, or descendant
// `//…`), binds the data reading of `doc_src` as `$doc` / `$input`, evaluates,
// and returns the match set. A `path_src` that parses but is NOT a path
// expression (an arithmetic call, a directive, a literal…) is rejected:
// `cx select` is a pure query surface, not a second program-eval entry point
// — it is capability-neutral by construction because a path read touches no
// effect point.
pub fn select_path(doc_src string, path_src string) !SelectResult {
	body := select_path_body(path_src)!
	doc_node := parse_input_doc(doc_src) or {
		return EvalError{
			code:    'cx-err:CXER0100'
			message: 'parse input: ${err.msg()}'
		}
	}
	return select_path_eval(doc_node, body)!
}

// select_path_on_node is select_path for a doc that is ALREADY a node —
// the caller holds the materialized tree and has nothing to re-parse.
// Same parse, same validation, same evaluator, so a query surface built
// on it cannot drift from `cx select` or from an inline `$doc/…` read;
// only the door differs. Used by the journal query verb, which filters
// hydrated entries against a caller-supplied CXPath (#782).
pub fn select_path_on_node(doc cx.Node, path_src string) !SelectResult {
	body := select_path_body_cached(path_src)!
	mut box := select_env_take()
	res := select_path_eval_in(doc, body, mut box.env)!
	select_env_give(box)
	return res
}

// select_path_count_on_node is the count-only door (cx-core-code#389): the
// number of nodes `path_src` matches in `doc`, as select_path_on_node counts
// them, with nothing rendered. The path text is parsed once a process
// (select_path_body_cached). A caller asking one path of many docs holds a
// SelectQuery instead, which keeps one env for them all.
pub fn select_path_count_on_node(doc cx.Node, path_src string) !int {
	body := select_path_body_cached(path_src)!
	mut box := select_env_take()
	n := select_path_count_in(doc, body, mut box.env)!
	select_env_give(box)
	return n
}

// The env pool (cx-core-code#389): a sandbox env is ~24 KB of maps
// (new_sandbox_env's ProgramState), and a one-shot door built one at every
// call — 24.5 KB of the count door's 24.9 KB a call before the pool. A door
// takes an env from the pool and gives it back after a call that answered; an
// env whose evaluation raised is dropped, never reused. A path read binds only
// \$doc / \$input (rebound at every call) and touches no effect point, so the
// env a call leaves is the env the next call needs. At most
// select_env_pool_max envs are kept (one a thread asking at once).
const select_env_pool_max = 8

@[heap]
struct SelectEnvBox {
mut:
	env MatchEnv
}

__global g_select_env_pool []&SelectEnvBox

fn select_env_take() &SelectEnvBox {
	g_select_path_mu.@lock()
	if g_select_env_pool.len > 0 {
		box := g_select_env_pool.pop()
		g_select_path_mu.unlock()
		return box
	}
	g_select_path_mu.unlock()
	return &SelectEnvBox{
		env: new_sandbox_env()
	}
}

fn select_env_give(box &SelectEnvBox) {
	g_select_path_mu.@lock()
	if g_select_env_pool.len < select_env_pool_max {
		g_select_env_pool << box
	}
	g_select_path_mu.unlock()
}

// SelectQuery is one CXPath asked of many docs (cx-core-code#389; the journal's
// query verb asks it of every entry): the path parsed and checked once, and one
// sandbox env whose $doc / $input are rebound for each doc. journal:query made a
// parse, an env and a rendering of the match set for each entry — 28.5 KB an
// entry over 12,000 entries, to read a count (cx-platform-store#161).
@[heap]
pub struct SelectQuery {
	body cx.ProgramNode
mut:
	env MatchEnv
}

// select_path_query parses and checks `path_src` as select_path_on_node does
// (the same refusals) and answers a query to ask it of docs.
pub fn select_path_query(path_src string) !&SelectQuery {
	body := select_path_body_cached(path_src)!
	return &SelectQuery{
		body: body
		env:  new_sandbox_env()
	}
}

// count is the number of nodes the query's path matches in `doc`.
pub fn (mut q SelectQuery) count(doc cx.Node) !int {
	return select_path_count_in(doc, q.body, mut q.env)!
}

// select_path_count_in evaluates a checked path body against `doc` in `env`
// and counts the matches (select_result_count), rendering nothing.
fn select_path_count_in(doc cx.Node, body cx.ProgramNode, mut env MatchEnv) !int {
	env.bind_set('doc', doc)
	env.bind_set('input', doc)
	return select_result_count(eval(body, mut env)!)
}

// The path cache (cx-core-code#389): a checked path body by its text, so a path
// asked of many docs is parsed once a process. A body is an immutable parse
// result, shared as the module loader's parse cache shares def bodies; a text
// that does not parse or is not a path is not kept (it re-raises from the text).
// The map is bounded: at select_path_cache_max entries it is emptied before
// the next one is kept. The mutex is made in the module's init (a zeroed
// value-typed mutex is not a usable pthread mutex on Darwin).
const select_path_cache_max = 256

// SelectPathBody is a cached path's checked body.
@[heap]
struct SelectPathBody {
	body cx.ProgramNode
}

__global (
	g_select_path_cache  map[string]&SelectPathBody
	g_select_path_mu     &sync.Mutex
	g_select_path_parses u64
)

// select_path_cache_init runs from the module's init(), before any thread.
fn select_path_cache_init() {
	g_select_path_mu = sync.new_mutex()
	g_select_path_cache.clear()
	g_select_env_pool.clear()
}

// select_path_cache_clear empties the path cache (a test's fresh start).
fn select_path_cache_clear() {
	g_select_path_mu.@lock()
	g_select_path_cache.clear()
	g_select_path_mu.unlock()
}

// select_path_parses is the number of path texts parsed (select_path_body).
fn select_path_parses() u64 {
	return g_select_path_parses
}

// select_path_body_cached is select_path_body read through the path cache.
fn select_path_body_cached(path_src string) !cx.ProgramNode {
	g_select_path_mu.@lock()
	if b := g_select_path_cache[path_src] {
		g_select_path_mu.unlock()
		return b.body
	}
	g_select_path_mu.unlock()
	body := select_path_body(path_src)!
	g_select_path_mu.@lock()
	if g_select_path_cache.len >= select_path_cache_max {
		g_select_path_cache.clear()
	}
	g_select_path_cache[path_src] = &SelectPathBody{
		body: body
	}
	g_select_path_mu.unlock()
	return body
}

// select_path_body parses and validates a CXPath value expression,
// shared by both doors.
fn select_path_body(path_src string) !cx.ProgramNode {
	g_select_path_parses++
	if path_src.trim_space().len == 0 {
		return EvalError{
			code:    'cx-err:CXER0100'
			message: 'select: PATH must be non-empty'
		}
	}
	prog := code_parse_program(path_src) or {
		return EvalError{
			code:    'cx-err:CXER0100'
			message: 'path parse: ${err.msg()}'
		}
	}
	body := prog.body
	is_path := match body {
		cx.ProgramPathExpr { true }
		// `$doc`, `$doc/user@name`, … — a binding read with (or without)
		// BindingPath steps; only $doc / $input are bound, so anything else
		// surfaces the evaluator's unbound-variable error.
		cx.ProgramBinding { body.type_test() == '' && !body.is_rest() }
		else { false }
	}
	if !is_path {
		return EvalError{
			code:    'cx-err:CXER0100'
			message: 'PATH must be a CXPath path expression (\$doc/…, /… or //…), got: ${path_src}'
		}
	}
	return body
}

fn select_path_eval(doc_node cx.Node, body cx.ProgramNode) !SelectResult {
	mut env := new_sandbox_env()
	return select_path_eval_in(doc_node, body, mut env)!
}

fn select_path_eval_in(doc_node cx.Node, body cx.ProgramNode, mut env MatchEnv) !SelectResult {
	env.bind_set('doc', doc_node)
	env.bind_set('input', doc_node)
	result := eval(body, mut env)!
	count := select_result_count(result)
	rendered := render(result, 'cx')!
	return SelectResult{
		rendered: rendered
		count:    count
	}
}

// select_result_count is the match count of an evaluated path's value.
fn select_result_count(result cx.Node) int {
	return match result.kind() {
		.element {
			result_el := result.element()
			// The name-less wrapper is the node-set materialization; its
			// item count IS the match count (0 for the empty set). Named
			// elements are single matches.
			if result_el.name == '' { result_el.items.len } else { 1 }
		}
		else { 1 }
	}
}
