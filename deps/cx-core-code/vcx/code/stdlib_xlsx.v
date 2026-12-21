module code

import cx

// stdlib_xlsx.v — the dispatch of cx-stdlib/xlsx's natives
// (spec/03-approved/stdlib/xlsx.md; cx-core-code#157). The codec is split by
// concern, every file `module code` as csv's and zip's are:
//
//   stdlib_xlsx.v          this dispatch, the error band, the shared value helpers
//   stdlib_xlsx_xml.v      the byte-level XML token scanner both formats read with
//   stdlib_xlsx_dates.v    date serial <-> date / datetime / time / duration (§2.4)
//   stdlib_xlsx_read.v     xlsx-parse, xlsx-sheet-names: the package, the parts, the cells
//   stdlib_xlsx_write.v    xlsx-emit: the parts, shared strings, the stylesheet
//   stdlib_xlsx_stream.v   the pull inflater, the block deflater, the streaming zip writer
//   stdlib_xlsx_rows_*.v   the handle verbs (rows, writer, write-sheet, write-row, finish),
//                          twinned on `-d cx_no_pack_io` as csv's handle readers are
//   stdlib_ods.v           ods-parse, ods-emit
//
// ── CX value model (eval.v markers + render_value; the csv precedent) ──
//   string   → ScalarType.string_type        int → int_type, i64
//   float    → float_type, f64               bool → bool_type
//   date     → date_type, "YYYY-MM-DD"       datetime → datetime_type, ISO-8601 text
//   time     → time_type, "HH:MM:SS[.fff]"   duration → duration_type, canonical text
//   sequence → Element{ name: '__cx_seq__' } array → Element{ name: '__cx_arr__' }
//   map      → cx.MapNode                    bytes → bytes_node / arg_bytes (stdlib_bytes.v)
//
// Errors are values: `[err code=cx-err:CXER75xx message=…]` through mk_err.

// §7 — the band CXER7500–CXER7599.
const xlsx_err_malformed = 'cx-err:CXER7500'
const xlsx_err_unsupported = 'cx-err:CXER7501'
const xlsx_err_sheet_not_found = 'cx-err:CXER7502'
const xlsx_err_invalid = 'cx-err:CXER7503'
const xlsx_err_writer_state = 'cx-err:CXER7504'
const xlsx_err_handle = 'cx-err:CXER7505'

fn xlsx_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'xlsx-parse' {
			if args.len != 2 {
				return none
			}
			b := arg_bytes(args[0]) or { return none }
			return xlsx_parse(b, args[1])
		}
		'xlsx-sheet-names' {
			if args.len != 1 {
				return none
			}
			b := arg_bytes(args[0]) or { return none }
			return xlsx_sheet_names(b)
		}
		'xlsx-emit' {
			if args.len != 1 {
				return none
			}
			return xlsx_emit(args[0])
		}
		'ods-parse' {
			if args.len != 1 {
				return none
			}
			b := arg_bytes(args[0]) or { return none }
			return ods_parse(b)
		}
		'ods-emit' {
			if args.len != 1 {
				return none
			}
			return ods_emit(args[0])
		}
		'xlsx-rows-iter', 'xlsx-writer', 'xlsx-write-sheet', 'xlsx-write-row', 'xlsx-finish' {
			return xlsx_handle_builtin(name, args)
		}
		else {
			return none
		}
	}
}

// ── shared value builders ────────────────────────────────────────────

fn xlsx_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

fn xlsx_arr(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_arr__'
		items: items
	})
}

// xlsx_map builds an insertion-ordered map from parallel keys and values.
fn xlsx_map(keys []string, vals []cx.Node) cx.Node {
	mut entries := []cx.MapEntry{cap: keys.len}
	for i, k in keys {
		entries << cx.mk_entry(k, vals[i])
	}
	return cx.mk_map(entries)
}
