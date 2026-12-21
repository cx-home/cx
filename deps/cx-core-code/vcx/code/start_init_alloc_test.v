module code

import cx

// start_init_alloc_test.v — cx-private#2068: what `code`'s init() allocates is
// paid by every process before main, a built executable's start-up included
// (the issue's bound: under 256 KB carved at a lib-free program's first mark).
//
// - The json emit stripes (cx-private#1923) live in a fixed global table with
//   value mutexes initialised in place: no heap block for start-up to allocate
//   (they were 32 mutexes and 32 pool arrays, 7,696 bytes on core 255d0efd).
// - A __global map or array is made live by the generated _vinit before any
//   init() runs; the registries' init functions do not make it again (each map
//   was allocated twice, ~11 KB on 255d0efd: the module parse cache 3,408 B per
//   make, the ring registries, the tz caches, the product and builtin registries).
//   They make only what _vinit cannot: the mutexes.
//
// Each figure is gc_total_allocated() across one call, vgc only.

const one_mutex_bytes = u64(64)

fn sia_alloc_of(f fn ()) u64 {
	$if vgc ? {
		a0 := gc_total_allocated()
		f()
		return gc_total_allocated() - a0
	} $else {
		return 0
	}
}

fn test_json_emit_stripes_take_no_heap() {
	a := sia_alloc_of(json_emit_buf_init)
	assert a == 0, 'json_emit_buf_init allocated ${a} bytes'
	// and every stripe still emits and pools
	out := json_emit_with(cx.mk_string('v1'), 0, false, false, 'null')
	assert render_canonical(out).contains('v1')
}

fn test_registry_inits_make_no_container_twice() {
	for name, f in {
		'ring_registry_init':           ring_registry_init
		'stdlib_builtin_registry_init': stdlib_builtin_registry_init
		'product_source_registry_init': product_source_registry_init
	} {
		a := sia_alloc_of(f)
		assert a == 0, '${name} allocated ${a} bytes'
	}
	for name, f in {
		'module_parse_cache_init': module_parse_cache_init
		'tzif_cache_init':         tzif_cache_init
	} {
		a := sia_alloc_of(f)
		assert a <= one_mutex_bytes, '${name} allocated ${a} bytes (its mutex is ${one_mutex_bytes})'
	}
	// the containers are live: a write and a read answer
	g_module_parse_seen['k'] = true
	assert g_module_parse_seen['k']
	g_tzif_miss['z'] = true
	assert 'z' in g_tzif_miss
	g_product_sources['cx-stdlib/x'] = 's'
	assert g_product_sources['cx-stdlib/x'] == 's'
}

@[noinline]
fn sia_churn() int {
	mut total := 0
	for r in 0 .. 32 {
		mut m := map[string]string{}
		for i in 0 .. 256 {
			m['k${r}_${i}'] = 'v${i}'
		}
		total += m.len
	}
	return total
}

// A pooled emit buffer is reached only through the stripe table: it survives
// collections there and the next emit on this thread reuses it.
fn test_pooled_emit_buffer_survives_collection() {
	out := json_emit_with(cx.mk_string('first'), 0, false, false, 'null')
	assert render_canonical(out).contains('first')
	k := json_emit_buf_stripe()
	assert json_emit_buf_tab[k].n > 0, 'the emit returned its buffer to its stripe'
	p := voidptr(json_emit_buf_tab[k].pool[json_emit_buf_tab[k].n - 1].sb.data)
	for _ in 0 .. 3 {
		_ = sia_churn()
		gc_collect()
	}
	$if vgc ? {
		st := vgc_addr_status(p)
		assert st != 0xff && st & 1 == 1, 'the pooled buffer was freed (status 0x${st.hex()})'
	}
	again := json_emit_with(cx.mk_string('second'), 0, false, false, 'null')
	assert render_canonical(again).contains('second')
}
