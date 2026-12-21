module arrow

import cx

// table_columns.v's contract: the stream of a table built in place is the
// stream export_populate_stream_bytes gives for the CXCol chunked table of the
// same cells (cx.emit_data_bin_chunked) — the same schema (root name, column
// names and formats, NULLABLE exactly when a cell is null), the same batches,
// the same values. Both streams are drained back to data-bin bytes by the one
// importer, and the bytes must be equal (cx-platform-store#29).

struct TcCell {
	null bool
	i    i64
	f    f64
	b    bool
	s    string
}

fn tc_cell_value(k TableColumnKind, c TcCell) cx.TableCellValue {
	if c.null {
		return cx.TableCellValue(cx.NullValue{})
	}
	return match k {
		.int64 { cx.TableCellValue(c.i) }
		.float64 { cx.TableCellValue(c.f) }
		.boolean { cx.TableCellValue(c.b) }
		.utf8 { cx.TableCellValue(c.s) }
	}
}

fn tc_type_name(k TableColumnKind) string {
	return match k {
		.int64 { 'int' }
		.float64 { 'float' }
		.boolean { 'bool' }
		.utf8 { 'string' }
	}
}

// the data-bin path: a CXCol table of the cells, emitted chunked at
// `batch_rows`, exported and drained back
fn tc_via_data_bin(name string, names []string, kinds []TableColumnKind, rows [][]TcCell, batch_rows int) ![]u8 {
	mut cols := []cx.TableColumn{}
	for j, n in names {
		cols << cx.TableColumn{
			name:      n
			type_name: tc_type_name(kinds[j])
		}
	}
	mut trows := [][]cx.TableCellValue{}
	for row in rows {
		mut tr := []cx.TableCellValue{}
		for j, c in row {
			tr << tc_cell_value(kinds[j], c)
		}
		trows << tr
	}
	root := cx.mk_element(cx.Element{
		name:  name
		table: &cx.TableData{
			cols: cols
			rows: trows
		}
	})
	framed := cx.emit_data_bin_chunked(cx.Document{ elements: [root] }, cx.ChunkedEmitOptions{
		chunk_size: if batch_rows > 0 { batch_rows } else { table_columns_batch_rows }
	})!
	stream := alloc_zero_arrow_stream()
	export_populate_stream_bytes(voidptr(stream), framed)!
	return import_drain_to_bytes(voidptr(stream))!
}

// the direct path: the same cells put into a TableColumns, its stream drained back
fn tc_via_columns(name string, names []string, kinds []TableColumnKind, rows [][]TcCell, batch_rows int) ![]u8 {
	mut t := new_table_columns(name, names, kinds, batch_rows)!
	defer {
		t.free()
	}
	for row in rows {
		for j, c in row {
			if c.null {
				t.put_null(j)
				continue
			}
			match kinds[j] {
				.int64 { t.put_int(j, c.i) }
				.float64 { t.put_float(j, c.f) }
				.boolean { t.put_bool(j, c.b) }
				.utf8 { t.put_str(j, c.s)! }
			}
		}
		t.end_row()!
	}
	assert t.len() == rows.len
	stream := alloc_zero_arrow_stream()
	t.export_stream(stream)
	return import_drain_to_bytes(voidptr(stream))!
}

fn tc_same(name string, names []string, kinds []TableColumnKind, rows [][]TcCell, batch_rows int) {
	a := tc_via_data_bin(name, names, kinds, rows, batch_rows) or { panic('data-bin path: ${err}') }
	b := tc_via_columns(name, names, kinds, rows, batch_rows) or { panic('columns path: ${err}') }
	assert a == b, 'the direct stream differs from the data-bin path (${a.len} vs ${b.len} bytes)'
}

// the store's part shape: two never-null text columns, then promoted columns of
// each kind, some with nulls (a document lacking the field, or a cell its
// column's type does not take), one all null, text that reads as other types
fn tc_store_rows(n int) [][]TcCell {
	mut rows := [][]TcCell{}
	for i in 0 .. n {
		rows << [
			TcCell{
				s: 'key-${i}'
			},
			TcCell{
				s: "[row id='o-${i}' [customer 'c-${i % 7}'] [total '0.0${i % 10}']]"
			},
			TcCell{
				null: i % 3 == 1
				i:    i64(i) * 1000003 - 5
			},
			TcCell{
				null: i % 5 == 4
				f:    f64(i) / 8.0 - 1.5
			},
			TcCell{
				null: i % 4 == 2
				b:    i % 2 == 0
			},
			TcCell{
				s: match i % 4 {
					0 { '0.01' }
					1 { 'true' }
					2 { '' }
					else { 'café ✓ ${i}' }
				}
			},
			TcCell{
				null: true
			},
			TcCell{
				null: i == n - 1
				s:    '2026-10-31T03:00:0${i % 10}Z'
			},
		]
	}
	return rows
}

const tc_names = ['__cx_key', '__cx_doc', 'n', 'x', 'paid', 'status', 'gone', 'updated_at']
const tc_kinds = [TableColumnKind.utf8, .utf8, .int64, .float64, .boolean, .utf8, .int64, .utf8]

fn test_a_table_built_in_place_streams_as_its_data_bin_table_does() {
	tc_same('cxstore_columnar', tc_names, tc_kinds, tc_store_rows(37), table_columns_batch_rows)
}

fn test_batches_split_where_the_chunked_writers_row_groups_do() {
	// 37 rows at 8 a batch: four full batches and a part one; a column's first
	// null in a later batch, and a batch with no null in a nullable column
	tc_same('cxstore_columnar', tc_names, tc_kinds, tc_store_rows(37), 8)
	tc_same('cxstore_columnar', tc_names, tc_kinds, tc_store_rows(16), 8)
	tc_same('cxstore_columnar', tc_names, tc_kinds, tc_store_rows(17), 1)
}

fn test_one_row_no_nulls_and_an_anonymous_table() {
	rows := [[TcCell{
		s: 'k'
	}, TcCell{
		i: -1
	}, TcCell{
		b: true
	}]]
	tc_same('', ['a', 'b', 'c'], [TableColumnKind.utf8, .int64, .boolean], rows, 0)
	tc_same('t', ['a', 'b', 'c'], [TableColumnKind.utf8, .int64, .boolean], rows, 0)
	tc_same('t', ['a', 'b', 'c'], [TableColumnKind.utf8, .int64, .boolean], [][]TcCell{}, 0)
}

fn test_a_row_that_misses_a_cell_is_refused() {
	mut t := new_table_columns('t', ['a', 'b'], [TableColumnKind.int64, .utf8], 0) or { panic(err) }
	defer {
		t.free()
	}
	t.put_int(0, 1)
	t.end_row() or {
		assert err.msg().contains('column `b` holds 0 cells')
		return
	}
	assert false, 'a row without its second cell was taken'
}

fn test_no_columns_is_refused() {
	new_table_columns('t', []string{}, []TableColumnKind{}, 0) or {
		assert err.msg().contains('0 names')
		return
	}
	assert false
}
