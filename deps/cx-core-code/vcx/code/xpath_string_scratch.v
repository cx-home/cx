@[has_globals]
module code

import cx
import strings

// xpath_string_scratch.v — https://github.com/cx-home/cx-core-code/issues/408: the string
// value of a generic element is built in ONE process-wide scratch builder and copied out
// once at its exact length, so a call allocates its answer and nothing else. A fresh
// builder a call (core main b1374e0c3) allocated 3.8x the answer — its estimate, a
// doubling regrow, str()'s copy — and on the issue's program (the same page read 50
// times) those bytes paid for collections that each mark the whole page: 3,200 children
// read 21-27x what 200 read, and 12.8x with the collector off. The scratch is taken by
// an atomic exchange; a call that finds it held (another thread, or a string value
// computed inside one) builds in a fresh builder as before. A scratch grown past
// xsv_scratch_keep bytes is let go after the call, so the process keeps at most that.
const xsv_scratch_keep = 1 << 20

__global (
	g_xsv_scratch_busy u32
	g_xsv_scratch      strings.Builder
)

// xsv_join answers the concatenated string values of `items` (xpath_string_value's
// generic-element rule, item by item through xpath_string_value_into).
fn xsv_join(items []cx.Node) string {
	if C.atomic_exchange_u32(voidptr(&g_xsv_scratch_busy), 1) != 0 {
		mut sb := strings.new_builder(items.len * 24 + 16)
		for c in items {
			xpath_string_value_into(c, mut sb)
		}
		return sb.str()
	}
	g_xsv_scratch.go_back_to(0)
	// a scratch smaller than the estimate takes it in one step, not a doubling from
	// zero (a fresh process's first big string value made ~15 blocks)
	want := items.len * 24 + 16
	if g_xsv_scratch.cap < want {
		g_xsv_scratch.ensure_cap(want)
	}
	for c in items {
		xpath_string_value_into(c, mut g_xsv_scratch)
	}
	nl := g_xsv_scratch.len
	g_xsv_scratch << u8(0)
	res := unsafe { (&u8(memdup_noscan(g_xsv_scratch.data, nl + 1))).vstring_with_len(nl) }
	if g_xsv_scratch.cap > xsv_scratch_keep {
		g_xsv_scratch = strings.new_builder(0)
	} else {
		g_xsv_scratch.go_back_to(0)
	}
	C.atomic_store_u32(voidptr(&g_xsv_scratch_busy), 0)
	return res
}
