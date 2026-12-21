@[has_globals]
module code

import os

// fused_build_presize.v — cx-core-code#309 piece 91 (build_presize; TPC-H q14, cx build --native):
// a hash join's integer-key partition of under 65,536 (key, row) pairs (fj_build_int, fused_join.v)
// has at most that many distinct keys, so its table is sized once from its pair count — it was
// doubled from 1,024 slots as keys arrived, every key placed again at each doubling: q14's part
// table (200,000 keys over the workers' partitions) grow_int 161 of fj_build_int's 220 samples,
// its zero-filled tables 83 (cell box-1-cea43, query window x20 with names per repetition, box-1
// arm64). A key's index is its order of arrival, whatever the table's size: every match is the
// one it was (both tiers: the one join).
//
// g_fj_build_presized counts the partition tables sized once (fused_build_presize_test.v);
// fj_build_presize_env_off (CX_FUSED_BUILD_PRESIZE=0) and g_fj_build_presize_off (a test's): grown
// from 1,024 slots, as before (a measurement reads both).
__global g_fj_build_presized = u64(0)
__global g_fj_build_presize_off = false

const fj_build_presize_env_off = os.getenv('CX_FUSED_BUILD_PRESIZE') == '0'
