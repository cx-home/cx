@[has_globals]
module code

import cx
import os

// fused_pres_bits.v — cx-core-code#273 piece 153 (pres_bits): a [?to-map] of a dense grouping
// whose pairs are ($key, LITERAL), the groups in their own order (no [where], [order-by] or
// [limit] after the group-by), is its presence table: one byte a key offset, 1 for a key some row
// holds (SfProbe.dense, the table fa_pres_map_of makes for a narrow range).
//
// TPC-H q22's $buyers — [?to-map [?for [in $o $orders] [group-by $o.o_custkey] [yield ($key,
// true)]]] — is read only by [where [not [$present [$map:get $buyers $c.c_custkey]]]]. The dense
// grouping made every group's first row, count and number in first-appearance order before the
// map (fa_dense_groups_par: box-1 arm64 q22 x20, prof-ce273g: fa_dense_scatter_rows 65 +
// fa_dense_fill 29 + fa_dense_scatter_mark 15 + fa_dense_minmax 7 of the query's 215 self
// samples). Now: the chunks' least and greatest keys on the workers (fa_dense_minmax), then each
// worker marks its chunks' key offsets in the one byte table (a byte already 1 is not written
// again, so a table's lines stay shared once its keys are met), and the keys are counted. The map's
// entries — its keys in first-appearance order, the walker's — are walked out of the rows only when
// a read needs them (FaPresBits.lazy_entries); a [$present] probe reads the table.

// g_fa_pres_bits counts the presence maps marked a byte a key (fused_pres_bits_test.v).
// fa_pres_bits_env_off (CX_FUSED_PRES_BITS=0) and g_fa_pres_bits_off (a test's): the dense
// grouping and fa_pres_to_map, as before (a measurement reads both).
__global g_fa_pres_bits = u64(0)
__global g_fa_pres_bits_off = false

const fa_pres_bits_env_off = os.getenv('CX_FUSED_PRES_BITS') == '0'

// FaPresBits is the source of the lazy map fa_pres_bits_map answers: the keys of field f of l's
// rows, each once in first-appearance order, each entry's value `lit`; the offsets run 0 .. span
// from mn.
struct FaPresBits {
	l    &cx.ShapedRecordList
	f    int
	mn   i64
	span int
	n    int
	lit  cx.Node
}

@[direct_array_access]
fn (z FaPresBits) lazy_entries() []cx.MapEntry {
	mut es := []cx.MapEntry{cap: z.n}
	mut seen := []u8{len: z.span}
	for ch in z.l.chunks {
		c := ch.col(z.f)
		for i in 0 .. ch.rows {
			v := c.int_value(i)
			x := int(v - z.mn)
			if seen[x] == 0 {
				seen[x] = 1
				es << cx.MapEntry{
					key_type:  .int_type
					key_value: cx.sv_of(v)
					value:     z.lit
				}
			}
		}
	}
	return es
}

// fa_pres_bits_mark writes 1 at the key offset of every row of the chunks c_lo .. c_hi into pd.
@[direct_array_access]
fn fa_pres_bits_mark(l &cx.ShapedRecordList, f int, mn i64, c_lo int, c_hi int, pd &u8) {
	for k in c_lo .. c_hi {
		ch := l.chunks[k]
		c := ch.col(f)
		w := c.width()
		if w == 8 {
			pv := unsafe { &i64(c.values_ptr()) }
			for i in 0 .. ch.rows {
				x := unsafe { pv[i] } - mn
				unsafe {
					if pd[x] == 0 {
						pd[x] = 1
					}
				}
			}
		} else if w == 4 {
			pv := unsafe { &i32(c.values_ptr()) }
			for i in 0 .. ch.rows {
				x := i64(unsafe { pv[i] }) - mn
				unsafe {
					if pd[x] == 0 {
						pd[x] = 1
					}
				}
			}
		} else {
			for i in 0 .. ch.rows {
				x := c.int_value(i) - mn
				unsafe {
					if pd[x] == 0 {
						pd[x] = 1
					}
				}
			}
		}
	}
}

// fa_pres_bits_map answers comprehension f over l — a [?to-map] whose pairs are ($key, LITERAL) of
// a dense grouping (fa_dense_ok) with nothing after the group-by — as the lazy presence map
// fa_pres_to_map answers, made from a byte table of the key offsets; none: another shape, a span
// the dense grouping or the dense probe declines, a [limit] below the keys, or the switch.
@[direct_array_access]
fn fa_pres_bits_map(f cx.ProgramForComp, p &FlPlan, l &cx.ShapedRecordList, fp &FaPlan) ?cx.Node {
	if fa_pres_bits_env_off || g_fa_pres_bits_off {
		return none
	}
	if !fa_dense_ok(p, fp) || !fp.isseq || fp.isstr || fp.tmap || fp.tuple || fp.parts.len != 1
		|| fp.having.len != 0 || fp.order.len != 0 || fp.opost.len != 0 || fp.pexprs.len != 0
		|| fp.seqo.len != 2 || fp.seqo[0] < 0 || fp.seqo[1] >= 0 || fp.seqlit.len != 2 {
		return none
	}
	if isnil(g_fa_map_comp) || g_fa_map_comp != voidptr(f.clauses.data)
		|| f.outer_form != .sequence || f.path.len != 0 {
		return none
	}
	mut k0 := fp.seqo[0]
	for fp.outs[k0].op == .alias {
		k0 = fp.outs[k0].a
	}
	if fp.outs[k0].op != .key {
		return none
	}
	lit := fp.seqlit[1]
	if !lit.is_scalar_node()
		|| lit.scalar_kind() !in [.int_type, .float_type, .bool_type, .string_type] {
		return none
	}
	fd := fp.parts[0]
	nch := l.chunks.len
	mut total := 0
	for ch in l.chunks {
		total += ch.rows
	}
	if total == 0 {
		return none
	}
	nw0 := fused_workers(nch)
	nw := if nw0 > nch { nch } else { nw0 }
	mut cmn := []i64{len: nch}
	mut cmx := []i64{len: nch}
	pmn := unsafe { &i64(cmn.data) }
	pmx := unsafe { &i64(cmx.data) }
	if nw > 1 {
		fw_run_pass(nw, fn [l, fd, nch, nw, pmn, pmx] (w int) {
			fa_dense_minmax(l, fd, nch * w / nw, nch * (w + 1) / nw, pmn, pmx)
		})
	} else {
		fa_dense_minmax(l, fd, 0, nch, pmn, pmx)
	}
	mut mn := i64(max_i64)
	mut mx := i64(min_i64)
	for k in 0 .. nch {
		mn = if cmn[k] < mn { cmn[k] } else { mn }
		mx = if cmx[k] > mx { cmx[k] } else { mx }
	}
	d := mx - mn
	if d < 0 || d >= i64(fa_dense_span_max) || d >= i64(2) * i64(total) + i64(fa_dense_span_pad) {
		return none
	}
	span := int(d) + 1
	mut dt := []u8{len: span}
	pd := unsafe { &u8(dt.data) }
	if nw > 1 {
		fw_run_pass(nw, fn [l, fd, mn, nch, nw, pd] (w int) {
			fa_pres_bits_mark(l, fd, mn, nch * w / nw, nch * (w + 1) / nw, pd)
		})
	} else {
		fa_pres_bits_mark(l, fd, mn, 0, nch, pd)
	}
	mut n := 0
	for b in dt {
		n += int(b)
	}
	// the dense probe's span (fa_pres_map_of), and a [limit] that keeps every key
	if u64(d) >= sp_dense_span(n) || (fp.limit >= 0 && n > fp.limit) {
		return none
	}
	mut sp := &SfProbe{}
	sp.dense = dt
	sp.dmin = mn
	g_sp_dense_probes++
	pl := &FlLookup{
		pres: true
		sp:   sp
	}
	flags := cx.entries_flags([
		cx.MapEntry{
			key_type:  .int_type
			key_value: cx.sv_of(mn)
			value:     lit
		},
	])
	mv := cx.mk_lazy_map(n, flags, FaPresBits{
		l:    l
		f:    fd
		mn:   mn
		span: span
		n:    n
		lit:  lit
	})
	fl_pre_put(mv, pl)
	g_fa_pres_bits++
	return mv
}
