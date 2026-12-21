module code

// native_host_ctx_alloc_test.v — https://github.com/cx-home/cx-core-code/issues/395
// (the native tier's load-phase heap). Every native call (native_try_x) builds
// its host context, an NHostCtx, in its own frame. Two of its lists, serr
// (cx.Node) and sidx (i64), had no default, so V built an empty array literal
// (one heap block each) for them at every call, and a [par] worker's context
// left psites empty the same way: three blocks a call. On box-2 12-08 (cx-dev
// of core 360f9e660, the 40-unit program of native_tier_resident_cost_test.v,
// warm cache, VGC_ONE_THREAD_LIFT=0) a breakpoint on every span the collector
// carved read 154 carves between collections 0 and 1, 216 between 4 and 5 and
// 197 between 12 and 13, all of them from native_try_x in __new_array /
// __new_array_noscan pairs; CX_NATIVE=0 carved none there. Those spans stayed
// carved, which is the span spread of the issue (645 vs 224).
//
// The count is deterministic: the host context a native call builds, built
// 1,000 and 101,000 times, the thread's allocated bytes compared. Building it
// allocates nothing.

fn nhc_call(ni &NIn, cdm &CompiledDef, cenv &MatchEnv) int {
	// as native_try_x builds it
	hctx := NHostCtx{
		ni:     unsafe { ni }
		hosts:  cdm.native.hosts
		psites: cdm.native.psites
		env:    unsafe { cenv }
	}
	return hctx.serr.len + hctx.sidx.len + hctx.eat
}

fn nhc_worker(ni &NIn, hosts []NHost, wenv &MatchEnv) int {
	// as a [par] worker's part (native_par_part_hc) builds it
	hc := NHostCtx{
		ni:    unsafe { ni }
		hosts: hosts
		env:   unsafe { wenv }
	}
	return hc.serr.len + hc.sidx.len + hc.psites.len
}

fn nhc_alloc(n int) (u64, int) {
	ni := NIn{
		arena: NArena{
			chunks: unsafe { native_no_u64s }
			spare:  unsafe { native_no_ptrs }
		}
		opqs:  unsafe { native_no_nodes }
		cg:    unsafe { native_no_caches }
	}
	cdm := &CompiledDef{}
	cenv := &MatchEnv{}
	mut s := 0
	a0 := gc_thread_allocated()
	for _ in 0 .. n {
		s += nhc_call(&ni, cdm, cenv)
		s += nhc_worker(&ni, cdm.native.hosts, cenv)
	}
	return gc_thread_allocated() - a0, s
}

fn test_a_native_call_builds_its_host_context_without_a_heap_block() {
	nhc_alloc(10)
	a_small, s_small := nhc_alloc(1000)
	a_big, s_big := nhc_alloc(101_000)
	assert s_small == -1000 && s_big == -101_000
	per := f64(i64(a_big) - i64(a_small)) / 100_000.0
	println('native_host_ctx_alloc: 1,000 contexts ${a_small} B, 101,000 contexts ${a_big} B (${per:.1f} B a call)')
	assert a_big <= a_small + 1024, 'building a native call host context allocated ${per:.1f} B a call (${a_big} B over 101,000 calls, ${a_small} B over 1,000): a list of NHostCtx with no default is an empty array literal, one heap block a call (https://github.com/cx-home/cx-core-code/issues/395)'
}
