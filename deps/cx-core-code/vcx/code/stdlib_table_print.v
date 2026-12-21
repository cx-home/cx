module code

import cx
import math
import os

// stdlib_table_print.v — a result as a plain-text table (cx pivots, cx-core-code#256; table.md §6a):
// table:render answers the text, table:print writes it to standard output (fd 1, the invocation's
// answer channel — capability-free as env:write-line is, RULED: 1316-c2). The columns are the union
// of the row keys in first-seen order, or {columns: (…)} pinned; a header line, then one line per
// row, the cells of a column padded to its widest; a number right-aligned, text left-aligned, a
// null or a missing key an empty cell; {limit: n} cuts a longer table with a "... k more rows"
// line. A column of numbers right-aligns its header too; lines carry no trailing blanks.

const table_print_sep = '  '

fn table_cell_text(n cx.Node) (string, bool) {
	m := meta_unwrap(n)
	if m.is_scalar_node() {
		k := m.scalar_kind()
		if k == .null_type {
			return '', false
		}
		num := k in [.int_type, .float_type, .decimal_type, .bigint_type]
		if k == .float_type {
			// a float reads as a number on a terminal (25.75, not cx's 2.575e1); nan and the
			// infinities keep their cx text
			f := m.scalar_value().float_value()
			if !math.is_nan(f) && !math.is_inf(f, 0) {
				return f.str(), true
			}
		}
		return xpath_string_value(m).replace('\n', '\\n'), num
	}
	return render_node(m).replace('\n', '\\n'), false
}

fn table_render_text(verb string, args []cx.Node) !string {
	rows := table_rows(verb, args[0])!
	o := table_opts(verb, if args.len > 1 { args[1] } else { cx.mk_null() }, ['columns', 'limit'])!
	mut cols := o.cols_of('columns')!
	if cols.len == 0 {
		cols = table_columns(rows)
	}
	limit := o.int_of('limit', -1, 0)!
	shown := if limit >= 0 && limit < rows.len { int(limit) } else { rows.len }
	mut text := [][]string{len: shown}
	mut num := [][]bool{len: shown}
	mut width := cols.map(it.runes().len)
	mut all_num := []bool{len: cols.len, init: true}
	mut any_val := []bool{len: cols.len}
	for i in 0 .. shown {
		mut ts := []string{len: cols.len}
		mut ns := []bool{len: cols.len}
		for j, c in cols {
			v := rows[i].get(c) or { cx.mk_null() }
			t, is_num := table_cell_text(v)
			ts[j] = t
			ns[j] = is_num
			if t != '' {
				any_val[j] = true
				if !is_num {
					all_num[j] = false
				}
			}
			if t.runes().len > width[j] {
				width[j] = t.runes().len
			}
		}
		text[i] = ts
		num[i] = ns
	}
	mut lines := []string{cap: shown + 2}
	mut head := []string{len: cols.len}
	for j, c in cols {
		head[j] = table_pad(c, width[j], all_num[j] && any_val[j])
	}
	lines << head.join(table_print_sep).trim_right(' ')
	for i in 0 .. shown {
		mut cells := []string{len: cols.len}
		for j in 0 .. cols.len {
			cells[j] = table_pad(text[i][j], width[j], num[i][j])
		}
		lines << cells.join(table_print_sep).trim_right(' ')
	}
	if shown < rows.len {
		more := rows.len - shown
		lines << '... ${more} more ${if more == 1 { 'row' } else { 'rows' }}'
	}
	return lines.join('\n')
}

fn table_pad(s string, w int, right bool) string {
	gap := w - s.runes().len
	if gap <= 0 {
		return s
	}
	return if right { ' '.repeat(gap) + s } else { s + ' '.repeat(gap) }
}

fn table_render(args []cx.Node) !cx.Node {
	return cx.mk_string(table_render_text('render', args)!)
}

fn table_print(args []cx.Node) !cx.Node {
	t := table_render_text('print', args)!
	print(t + '\n')
	os.flush()
	return cx.mk_null()
}
