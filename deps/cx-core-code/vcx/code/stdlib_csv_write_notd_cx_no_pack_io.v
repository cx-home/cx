module code

import cx
import os

// csv:write (cx pivots, cx-core-code#256; csv.md §3.2): a result's rows written to a CSV file in
// one call — csv:emit's text (the union of the row keys in first-seen order, or {columns: (…)}
// pinned; quoted as csv:rows reads, so csv:rows of the file gives the rows back, text for text,
// a decimal's digits as written) at the path. security.md §2.1's `write` effect point: the grant
// and the write roots are charged before any byte is written; a path that cannot be opened is an
// error naming it. With io compiled out (stdlib_csv_write_d_cx_no_pack_io.v) it is not callable.
fn csv_write_builtin(args []cx.Node) ?cx.Node {
	if args.len != 3 {
		return none
	}
	path := csv_arg_str(args[1]) or {
		return mk_err('cx-err:CXER0100', 'E_ARG: csv:write: the path must be a string, got ${operand_kind_label(args[1])}')
	}
	// the write effect point is charged before any other argument is read (security.md §2.1):
	// with nothing granted every call that names a path is refused CXER0271 first
	if r := cap_guard_path('write', path, 'csv-write ${path}') {
		return r
	}
	mut d := CsvDialect{}
	if !args[2].is_null() {
		keys, vals, ok := csv_map_entries(args[2])
		if !ok {
			return mk_err('cx-err:CXER0100', 'E_ARG: csv:write: the options are a map {columns: (…)}, got ${operand_kind_label(args[2])}')
		}
		for i, k in keys {
			if k != 'columns' {
				return mk_err('cx-err:CXER0100', 'E_ARG: csv:write: unknown option "${k}" — the option is columns')
			}
			cols := csv_seq_items(vals[i]) or { [vals[i]] }
			for c in cols {
				s := csv_node_str(c) or {
					return mk_err('cx-err:CXER0100', 'E_ARG: csv:write: columns lists column names (strings), got ${operand_kind_label(c)}')
				}
				d.columns << s
			}
			d.has_columns = true
		}
	}
	text := csv_emit(args[0], d)
	if is_err_node(text) {
		return text
	}
	body := csv_node_str(text) or { '' }
	os.write_file(path, body) or { return io_os_err_e('csv:write', path, err) }
	return cx.mk_null()
}
