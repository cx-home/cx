@[has_globals]
module code

import cx
import os

// fused_dict_tab.v — cx-core-code#309: a worker makes a dictionary's keep table once for its range
// of chunks. A [where] that compares a text field with a literal is judged a row by its dictionary
// entry's keep (SfCol.tab: every [where] on the field — a comparison, the field's and / or / not
// tree, a lookup map's probe — read once an entry, sf_cols_of). Every chunk of a loaded list reads
// one dictionary (columnar.md §4.1), so the table a chunk made is the next chunk's too: making it
// again compared all of the dictionary's entries with every literal once a chunk — TPC-H q14 at
// SF1 on box-p (cell box-p-cea24): 15 of the selection workers' 31 ms, 2,526 ship dates against two
// literals for each of lineitem's 92 chunks — and took a fresh array a chunk from the heap, under
// its lock on the grouped pass's workers (fl_scan).
//
// SfTabs is ONE plan's tables on ONE worker: a table is the keep of every [where] the plan has on
// a field, so a cache is never read through another plan (sf_keep_ors's sub-plans make their own,
// uncached). A table is found by its field and its dictionary's values and length — a dictionary
// with other values or more entries gets a new table, which takes the field's place. The chunks'
// dictionaries live as long as the pass's list, so a values pointer names one dictionary for the
// cache's whole life. A table handed out is only read (sf_cols_of alone writes SfCol.tab, and
// never a table it found).

// g_sf_tab_reuses counts the chunks' dictionary fields that read a table their worker had made
// (fused_dict_tab_test.v). sf_tab_env_off (CX_FUSED_DICT_TAB=0) and g_sf_tab_off (a test's): a
// table a chunk, as before (a measurement reads both).
__global g_sf_tab_reuses = u64(0)
__global g_sf_tab_off = false

const sf_tab_env_off = os.getenv('CX_FUSED_DICT_TAB') == '0'

struct SfTabs {
mut:
	off  bool
	fs   []int     // the field
	dps  []voidptr // its dictionary's values
	lens []int     // and length
	tabs [][]bool
}

// sf_tabs_of answers a worker's empty cache for one plan (off: it finds and keeps nothing).
fn sf_tabs_of() SfTabs {
	return SfTabs{
		off: sf_tab_env_off || g_sf_tab_off
	}
}

// find answers the place of field f's table for dictionary `d`, or -1.
@[direct_array_access]
fn (ts &SfTabs) find(f int, d &cx.Column) int {
	if ts.off {
		return -1
	}
	dp := d.values_ptr()
	if isnil(dp) {
		return -1
	}
	n := d.len()
	for i in 0 .. ts.fs.len {
		if ts.fs[i] == f && ts.dps[i] == dp && ts.lens[i] == n {
			return i
		}
	}
	return -1
}

// put keeps `tab` as field f's table for dictionary `d` (in the place of the field's last one).
@[direct_array_access]
fn (mut ts SfTabs) put(f int, d &cx.Column, tab []bool) {
	if ts.off {
		return
	}
	dp := d.values_ptr()
	if isnil(dp) {
		return
	}
	for i in 0 .. ts.fs.len {
		if ts.fs[i] == f {
			ts.dps[i] = dp
			ts.lens[i] = d.len()
			ts.tabs[i] = tab
			return
		}
	}
	ts.fs << f
	ts.dps << dp
	ts.lens << d.len()
	ts.tabs << tab
}
