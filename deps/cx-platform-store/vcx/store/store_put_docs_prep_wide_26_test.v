module store

// https://github.com/cx-home/cx-platform-store/issues/26 (store-put profile, w26 2M on box-2,
// store 8d7c298): a put-docs batch's prep (canonical text, address, parse) runs before the
// op-lock as a synchronous phase — the caller's own range was 467 and the whole prep 505 of
// put-docs' 6,391 main-thread samples on 8 workers (cx_node_hash_doc 3,485 worker samples), on
// a 28-core box. A 10,000-document batch now prepares on up to 16 workers (still never more
// than the cores, and every worker keeps at least half the threshold's share).
import runtime

fn test_a_bulk_load_batch_prepares_on_up_to_16_workers() {
	cpus := runtime.nr_cpus()
	want := if cpus < 16 { cpus } else { 16 }
	got := store_put_docs_prep_workers(10000)
	assert got == want, 'a 10,000-document batch prepares on ${got} workers with ${cpus} cores (want ${want})'
	// the batch bound (65,536 documents) never takes more than 16
	assert store_put_docs_prep_workers(65536) == want
}
