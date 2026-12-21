@[has_globals]
module code

import cx
import os

// cx-core-code#309 piece 134 (values_direct): [$map:values] reads the entries' values only.
//
// map_native_values took map_native_operand's entries, each with its key's canonical image (the
// key formatted, coerced and NFC-normalized: map_native_entries) and read only the values: TPC-H
// q15's [$max [$map:values $rev]] over 10,000 suppliers spent 18 of the caller's 106 query samples
// there, 8 in map_normalized_key_image (box-1 arm64, cx build --native, prof-cea66). A map operand
// of the right arity now gives its valued entries' values in entry (insertion) order — those
// map_native_entries lists, a declaration-only entry (MSS-4) left out — with no image made.
// Anything else (a wrong arity, a non-map) is map_native_operand's, as before.

// g_map_values_direct counts the reads made so (map_values_direct_test.v).
// map_values_direct_env_off (CX_MAP_VALUES_DIRECT=0) and g_map_values_direct_off (a test's): the
// entries' read, as before.
__global g_map_values_direct = u64(0)
__global g_map_values_direct_off = false

const map_values_direct_env_off = os.getenv('CX_MAP_VALUES_DIRECT') == '0'

// map_values_direct answers [$map:values]'s values for `args`, or none when they are not one map.
fn map_values_direct(args []cx.Node) ?[]cx.Node {
	if map_values_direct_env_off || g_map_values_direct_off || args.len != 1
		|| !args[0].is_map_node() {
		return none
	}
	es := args[0].map_node().entries()
	mut out := []cx.Node{cap: es.len}
	for e in es {
		if e.decl_kind() != '' {
			continue
		}
		out << e.value
	}
	g_map_values_direct++
	return out
}
