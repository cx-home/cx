module store

// cx-private#2037 READ 3 gather sweep (design-private2037n, P1X successor
// addendum): CX_2037_GATHER_MS overrides the most a commit leader's gather
// lasts, read at each open — milliseconds 0 to 1000, fractions allowed
// (0.5), 0 never gathers; unset or not a number = today's 8 ms. An open's
// own `gather-max-ms` option still wins over it.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import time

fn ge37_ns(root string, env string) i64 {
	if env == '' {
		os.unsetenv('CX_2037_GATHER_MS')
	} else {
		os.setenv('CX_2037_GATHER_MS', env, true)
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	assert !is_err_value(h), render_canonical(h)
	ms := store_for_guard(h) or { panic('store') }
	n := ms.gather_max_ns
	store_stdlib_builtin('store-close', [h]) or { panic('close') }
	return n
}

fn test_the_gather_env_sets_the_leaders_ceiling_at_open() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_ge37_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		os.unsetenv('CX_2037_GATHER_MS')
	}
	assert ge37_ns(root, '0.5') == i64(500 * time.microsecond)
	assert ge37_ns(root, '1') == i64(time.millisecond)
	assert ge37_ns(root, '0') == 0
	assert ge37_ns(root, '2') == i64(2 * time.millisecond)
	// unset, or a value that is not 0 to 1000 ms: today's 8 ms
	for v in ['', 'x', '-1', '1001'] {
		assert ge37_ns(root, v) == i64(8 * time.millisecond), 'CX_2037_GATHER_MS `${v}`'
	}
	// the open's own option wins over the env
	os.setenv('CX_2037_GATHER_MS', '0.5', true)
	h := store_stdlib_builtin('store-open-opts', [cx.mk_string('file://${root}'),
		cx.mk_map([cx.mk_entry('gather-max-ms', cx.mk_string('25'))])]) or { panic('open') }
	assert !is_err_value(h), render_canonical(h)
	ms := store_for_guard(h) or { panic('store') }
	assert ms.gather_max_ns == i64(25 * time.millisecond)
	store_stdlib_builtin('store-close', [h]) or { panic('close') }
}
