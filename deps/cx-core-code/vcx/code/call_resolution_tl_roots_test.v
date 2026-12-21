module code

// call_resolution_tl_roots_test.v — cx-home/cx-core-code#289. Call resolution
// kept its native-name, native-family and module-tail tables in thread-local
// globals (`@[thread_local]` = C `__thread`, the thread's dyld TLS block), and
// the collector scans no thread-local storage: once a thread had built them,
// their key and value buffers were reachable from nothing the collector reads,
// and a collection swept them while the thread still asked them
// (call_err_arg_answer -> call_name_resolves -> native_name_known /
// native_module_prefix_known). Here a thread builds the tables, keeps a COPY
// of every answer they hold, collects with allocation churn between the
// collections (so swept buffers are reused), and asks every name again:
// each must still resolve.

fn tl_roots_churn(round int) int {
	mut keep := []string{}
	for i in 0 .. 20_000 {
		keep << 'churn-${round}-${i}-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'
	}
	return keep.len
}

fn tl_roots_reader() string {
	// build the tables on THIS thread
	_ := native_name_known('str-at')
	_ := native_module_prefix_known('strings')
	mut names := []string{}
	for k, _ in cx_native_names {
		names << k.clone()
	}
	mut tails := []string{}
	for k, _ in cx_module_tails {
		tails << k.clone()
	}
	if names.len == 0 || tails.len == 0 {
		return 'empty tables: names=${names.len} tails=${tails.len}'
	}
	mut wrong := 0
	for round in 0 .. 6 {
		gc_collect()
		_ := tl_roots_churn(round)
		gc_collect()
		for n in names {
			if !native_name_known(n) {
				wrong++
			}
		}
		for t in tails {
			if !native_module_prefix_known(t) {
				wrong++
			}
		}
	}
	if wrong > 0 {
		return '${wrong} answers changed after collections (${names.len} names, ${tails.len} tails, 6 rounds)'
	}
	return ''
}

fn test_call_resolution_tables_survive_collections_on_a_thread() {
	for _ in 0 .. 3 {
		t := spawn tl_roots_reader()
		msg := t.wait()
		assert msg == '', msg
	}
}
