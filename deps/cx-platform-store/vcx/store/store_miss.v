module store

import cx

// store_miss.v — the one question a verb asks before it calls a missing /
// unreconstructable object corruption (cx-platform-store#120, #125). Moved
// out of store_remote_read.v when the remote subtree reader went with the
// http(s) store location (cx-platform-store#144).

// store_miss_err is THE question a verb asks before it calls a missing / un-
// reconstructable object corruption (cx-platform-store#120, the A5 rule: a
// failed read is never 'corrupt'): the s3 backend's recorded failed fetch
// (store_s3_fail_err, #213), else the object wire's (store_objwire_err,
// #212) — both records, one question (cx-platform-store#125 design point 2;
// the remote subtree reader's record went with http(s), cx-platform-store#144).
// none = nothing was recorded: the miss is real. store_integrity_err (the one
// CXER1120 constructor) asks it.
fn store_miss_err(mut ms MemStore) ?cx.Node {
	if fe := store_s3_fail_err(mut ms) {
		return fe
	}
	return store_objwire_err(mut ms)
}

// store_miss_pending says whether either of store_miss_err's records (s3,
// object wire) holds a failed fetch — WITHOUT taking it, so
// the caller's later store_miss_err still answers with it
// (cx-platform-store#125 AMENDMENT 1: pc_transfer asks after the walk).
fn store_miss_pending(ms &MemStore) bool {
	mut mm := unsafe { ms }
	if mm.backend == 's3' {
		if be := store_s3_concrete(mut mm) {
			if be.fail_status != 0 {
				return true
			}
		}
	}
	if be := mm.obj_backend {
		if be is RemoteObjectBackend {
			if be.fail_status != 0 {
				return true
			}
		}
	}
	return false
}
