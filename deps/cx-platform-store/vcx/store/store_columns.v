module store

import code { is_err_value, mk_err }
import cx

// store_columns.v — `[$store:columns S PATH NAMES]` (store.md §6.2;
// cx-platform-store#93, the scan contract between the store and the column
// engine): one record for each element `[$store:source S PATH]` answers, in
// its order, with one field for each of NAMES the element carries as an
// attribute — the attribute's typed value, as `$e@name` reads it. The answer
// is a shaped record list (cx.ShapedRecordList: typed columns, a chunk every
// 65,536 rows), so a comprehension whose generator reads it runs on the column
// engine, and what the statement holds is the columns it asked for.
//
//   - an element that lacks an attribute reads the field absent (NULL is
//     absence): its record has no such key;
//   - no value is coerced: an attribute whose values differ in kind is a union
//     column, each cell its own kind;
//   - a path that reaches anything but elements refuses CXER5012.
//
// The scan is `$store:source`'s (the same documents, the same order, the same
// indexes narrowing it), taken through its sink a few hundred documents at a
// time: a document's node is read, its rows' attributes are copied into the
// column builders, and the node is dropped — no document outlives its turn.

// a scan collects once this many bytes were allocated since the last collect: a document's
// decoded node is garbage once its attributes are copied, so the heap stays at the columns
// plus a few thousand documents' garbage (not every document the scan visited)
const store_columns_churn = u64(16 * 1024 * 1024)

// StoreColumnsSink is the scan sink's state: the builder the rows go to
struct StoreColumnsSink {
	names []string
	mark  bool // no name asked for: each row is the one-field record {_: true} (store_columns_scan)
mut:
	b    &cx.RecordListBuilder = unsafe { nil }
	rows int
	seen int // documents' matches since the last churn check
	bad  string // the first row that is not an element, rendered (a refusal)
}

// store_attr_scalar is an attribute's value as `$e@name` answers it (cxdm.md
// §2.4, the evaluator's attr_scalar_node): the scalar value with the type its
// variant implies, or the ascribed type when the attribute carries one (atom,
// date, decimal, the sized numerics)
fn store_attr_scalar(a cx.Attribute) cx.ScalarNode {
	mut dt := match a.value.kind() {
		.bool_kind { cx.ScalarType.bool_type }
		.int_kind { cx.ScalarType.int_type }
		.float_kind { cx.ScalarType.float_type }
		.null_kind { cx.ScalarType.null_type }
		.string_kind { cx.ScalarType.string_type }
	}
	if tname := a.data_type() {
		if t := cx.scalar_type_from_name(tname) {
			dt = t
		}
	}
	return cx.ScalarNode{
		value:     a.value
		data_type: dt
	}
}

// store_columns_push appends one row's record: the named attributes the
// element carries, in NAMES' order
fn store_columns_push(mut s StoreColumnsSink, row cx.Node) {
	if s.bad != '' {
		return
	}
	if !row.is_element() {
		s.bad = code.render_canonical(row)
		return
	}
	el := row.element()
	mut es := []cx.MapEntry{cap: s.names.len}
	for n in s.names {
		for a in el.attrs {
			if a.name == n {
				es << cx.mk_entry(n, cx.mk_scalar_node(store_attr_scalar(a)))
				break
			}
		}
	}
	if s.mark {
		es << cx.mk_entry('_', cx.mk_bool(true))
	}
	s.b.push_item(cx.mk_map(es))
	s.rows++
}

// store_columns_take is the scan's sink: the matches since the last call
fn store_columns_take(ctx voidptr, ms []StoreQueryMatch) bool {
	mut s := unsafe { &StoreColumnsSink(ctx) }
	for m in ms {
		store_columns_push(mut s, m.node)
	}
	s.seen += ms.len
	if s.seen >= 4096 {
		s.seen = 0
		gc_collect_if_churned(store_columns_churn, .allocated)
	}
	return s.bad == ''
}

// store_columns_names reads NAMES: an array or a sequence of strings
fn store_columns_names(n cx.Node) ?[]string {
	items := if n.is_array_node() { n.array_items() } else { store_seq_items(n) }
	mut out := []string{cap: items.len}
	for it in items {
		if !it.is_scalar_node() || !it.scalar_node().value.is_string() {
			return none
		}
		nm := it.scalar_node().value.string_value()
		if nm == '' || nm in out {
			return none
		}
		out << nm
	}
	return out
}

// store_columns is the builtin: [$store-columns STORE PATH NAMES]
fn store_columns(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err('cx-err:CXER0100', 'store:columns — wants a store, a path and the attribute names')
	}
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	path_text := (store_arg_str(args[1]) or { return none }).trim_space()
	names := store_columns_names(args[2]) or {
		return mk_err('cx-err:CXER0100', 'store:columns — the names are an array of distinct, non-empty strings')
	}
	return store_columns_scan(args[0], ms, path_text, names, false)
}

// store_columns_scan is the scan behind the builtin and behind a planar query's column
// sources (store_colscan.v). `mark`: with no name to read, each row is the record {_: true} —
// a planar source read for its rows alone (SELECT count(*)) is then a list of one bit a row,
// which no expression of the statement names.
fn store_columns_scan(hv cx.Node, ms &MemStore, path_text string, names []string, mark bool) ?cx.Node {
	mut s := &StoreColumnsSink{
		names: names
		mark:  mark && names.len == 0
		b:     cx.new_record_list_builder()
	}
	if store_remote_active(ms) || ms.backend == 'columnar' || ms.placed
		|| (store_columnar_pending(ms) && !ms.read_only) {
		// a store whose rows another executor answers (the wire, the columnar
		// parts, a store over groups): its `$store:source` rows, read whole
		r := store_source([hv, cx.mk_string(path_text)]) or { return none }
		if is_err_value(r) {
			return r
		}
		for it in store_seq_items(r) {
			store_columns_push(mut s, it)
		}
	} else {
		sink := StoreQuerySink{
			take: store_columns_take
			ctx:  voidptr(s)
		}
		mut none_derived := map[string]string{}
		tail, qerr, qok := store_query_scan_sink(ms, path_text, unsafe { nil }, mut none_derived,
			&sink)
		if !qok {
			return qerr
		}
		for m in tail {
			store_columns_push(mut s, m.node)
		}
		// the scan's garbage back to the OS (the process keeps the columns), and the pages of
		// the packs and cold images it faulted in out of the resident set (store.md §10.1)
		gc_collect()
		mut m := unsafe { ms }
		store_lock_enter(mut m)
		store_renew_maps(mut m)
		store_lock_exit(mut m)
	}
	if s.bad != '' {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: store:columns — `${path_text}` reaches a value that is not an element (${s.bad}); columns are read from elements\' attributes')
	}
	return cx.mk_shaped_record_list(code.seq_marker_name, s.b.finish())
}
