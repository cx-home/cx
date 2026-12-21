module code

// io_path_args_test.v — https://github.com/cx-home/cx-private/issues/2052: every io primitive's call asks
// io_guard_paths which of its arguments name a path, and io_path_arg_indexes answered a fresh array each time —
// an allocation for each of fasta 25M's 4.17 million [$io:write-string] calls, a handle verb with no path at
// all (box-2 sample: 28 of the write call's 138 samples under io_guard_paths, most of them in the allocator).
// The answers are shared arrays now: the same indexes, no allocation.

fn test_io_path_arg_indexes_answers_shared_arrays() {
	assert io_path_arg_indexes('io-open') == [0]
	assert io_path_arg_indexes('io-read-file') == [0]
	assert io_path_arg_indexes('io-rename') == [0, 1]
	assert io_path_arg_indexes('io-copy') == [0, 1]
	assert io_path_arg_indexes('io-write-string').len == 0
	assert io_path_arg_indexes('io-close').len == 0
	a := io_path_arg_indexes('io-open')
	b := io_path_arg_indexes('io-read-file')
	assert a.data == b.data, 'each call of a one-path primitive answered a fresh array'
	c := io_path_arg_indexes('io-copy')
	d := io_path_arg_indexes('io-rename')
	assert c.data == d.data, 'each call of a two-path primitive answered a fresh array'
}
