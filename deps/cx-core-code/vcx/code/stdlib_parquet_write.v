module code

import arrow
import cx

// stdlib_parquet_write.v — a result's rows to a Parquet file in one call (cx pivots,
// cx-core-code#256): the native under [$parquet:write rows path {columns}]. The rows are records
// (maps); the columns are the union of their keys in first-seen order, or the `columns:` listed.
// Each column takes one Parquet type from its cells that are not null: every one an int → int64,
// every one an int or a float (a float among them) → float64, every one a bool → boolean, else
// utf8 — a decimal's digits as written, text as itself, any other value its cx text (a decimal
// keeps its digits as text: the Arrow writer here carries no decimal type). A null or a missing
// key is a null cell. The file is written by the columnar library's Parquet writer
// (arrow.write_parquet_columns), linked only where -d cx_arrow_files is (cx-columnar): elsewhere
// parquet_write_columns answers the error that says so (stdlib_parquet_notd_cx_arrow_files.v).
// security.md §2.1's `write` effect point: the grant and the write roots are charged before
// anything else is done; a path that cannot be opened is an error naming it.

const parquet_verb = '[\$parquet:write]'

fn parquet_write(args []cx.Node) cx.Node {
	if args.len < 2 || args.len > 3 {
		return mk_err('cx-err:CXER0100', 'E_ARG: ${parquet_verb} takes rows, a path and an optional {columns: (…)}')
	}
	pm := meta_unwrap(args[1])
	if !(pm.is_scalar_node() && pm.scalar_kind() == .string_type) {
		return mk_err('cx-err:CXER0100', 'E_ARG: ${parquet_verb} the path must be a string, got ${operand_kind_label(args[1])}')
	}
	path := cx.scalar_value_str_public(pm.scalar_value())
	if d := cap_guard_path('write', path, 'parquet-write ${path}') {
		return d
	}
	rows := table_rows('write', args[0]) or { return parquet_terr(err) }
	opts := if args.len > 2 { args[2] } else { cx.mk_map([]cx.MapEntry{}) }
	if e := opts_refuse_unknown_named(parquet_verb, table_e_option, 'E_TABLE_OPTION', opts, ['columns']) {
		return e
	}
	o := TOpts{
		verb: 'write'
		opts: opts
	}
	mut cols := o.cols_of('columns') or { return parquet_terr(err) }
	if cols.len == 0 {
		cols = table_columns(rows)
	}
	if cols.len == 0 {
		return mk_err(table_e_records, 'E_TABLE_NOT_RECORDS: ${parquet_verb} the rows have no column to write')
	}
	kinds := cols.map(parquet_column_kind(rows, it))
	mut t := arrow.new_table_columns('', cols, kinds, 0) or {
		return mk_err('cx-err:CXER0100', '${parquet_verb} ${err.msg()}')
	}
	defer {
		t.free()
	}
	for r in rows {
		for j, c in cols {
			v := meta_unwrap(r.get(c) or { cx.mk_null() })
			if is_null_cell(v) {
				t.put_null(j)
				continue
			}
			match kinds[j] {
				.int64 {
					t.put_int(j, v.scalar_value().int_value())
				}
				.float64 {
					f := if v.scalar_kind() == .int_type {
						f64(v.scalar_value().int_value())
					} else {
						v.scalar_value().float_value()
					}
					t.put_float(j, f)
				}
				.boolean {
					t.put_bool(j, v.scalar_value().bool_value())
				}
				.utf8 {
					s := if v.is_scalar_node() { xpath_string_value(v) } else { render_node(v) }
					t.put_str(j, s) or { return mk_err('cx-err:CXER0100', '${parquet_verb} ${err.msg()}') }
				}
			}
		}
		t.end_row() or { return mk_err('cx-err:CXER0100', '${parquet_verb} ${err.msg()}') }
	}
	parquet_write_columns(mut t, path) or {
		msg := err.msg()
		low := msg.to_lower()
		if low.contains('no such file') || low.contains('not found') || low.contains('failed to open') {
			return mk_err('cx-err:CXER3401', 'E_IO_NOT_FOUND: parquet:write ${path}: ${msg}')
		}
		if low.contains('permission denied') {
			return mk_err('cx-err:CXER3402', 'E_IO_PERMISSION_DENIED: parquet:write ${path}: ${msg}')
		}
		if msg.starts_with('E_NO_CALLABLE') {
			return mk_err('cx-err:CXER0136', msg)
		}
		return mk_err('cx-err:CXER0100', 'parquet:write ${path}: ${msg}')
	}
	return cx.mk_null()
}

// parquet_column_kind: the column's Parquet type from its cells that are not null (above).
fn parquet_column_kind(rows []TRow, col string) arrow.TableColumnKind {
	mut all_int := true
	mut all_num := true
	mut all_bool := true
	mut seen := false
	for r in rows {
		v := meta_unwrap(r.get(col) or { continue })
		if is_null_cell(v) {
			continue
		}
		seen = true
		k := if v.is_scalar_node() { v.scalar_kind() } else { cx.ScalarType.invalid_type }
		if k != .int_type {
			all_int = false
		}
		if k != .int_type && k != .float_type {
			all_num = false
		}
		if k != .bool_type {
			all_bool = false
		}
	}
	if !seen {
		return .utf8
	}
	if all_int {
		return .int64
	}
	if all_num {
		return .float64
	}
	if all_bool {
		return .boolean
	}
	return .utf8
}

// parquet_terr: a table-library refusal (a row that is not a record, a columns: of the wrong kind)
// named as [\$parquet:write]'s, its code kept.
fn parquet_terr(e IError) cx.Node {
	if e is TableError {
		if e.pass {
			return e.item
		}
		return mk_err(e.ecode, e.text.replace('[\$table:write]', parquet_verb))
	}
	return mk_err(table_e_option, e.msg())
}
