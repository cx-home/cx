module store

import code { cap_guard, is_err_value }
import cx
import cxnet

// store_blob_source.v — the store as `[?http-service]`'s BLOB SOURCE
// (cx-platform-net#22; net's http.md §14.5). net serves
// `[immutable-content prefix= store=$store]` and cannot import the store (store
// pins net), so net declares the hook and store_ring2_register installs these
// two (cxnet.register_blob_source_hook). The read is get-blob's: store.md
// §6.1's rehash at the read boundary (store_get_blob_local), the remote
// backends' own blob verbs, and the same per-op capability check the
// `[$store:get-blob]` verb applies on the eval path.

// store_blob_source_check — the clause's store= is an open Store handle.
fn store_blob_source_check(source cx.Node) ! {
	_, errn, ok := store_get_open(source)
	if !ok {
		return error(svc_err_msg(errn))
	}
}

// store_blob_source_read — the blob at `key` ('sha2-256:<hex>'): found with
// its octets, not found, or an error (integrity mismatch, closed store,
// capability, backend) that net answers 500 without serving anything. With
// `body` false a local store answers whether it holds the blob without reading
// it — a 304 needs no more.
fn store_blob_source_read(source cx.Node, key string, body bool) !cxnet.BlobFetch {
	ms, errn, ok := store_get_open(source)
	if !ok {
		return error(svc_err_msg(errn))
	}
	if serr := store_addr_shape_err(key) {
		return error(svc_err_msg(serr))
	}
	reqcap := store_op_host_cap('store-get-blob', ms)
	if reqcap != '' {
		if d := cap_guard(reqcap, 'store store-get-blob on ${ms.url}') {
			return error(svc_err_msg(d))
		}
	}
	if ms.remote != unsafe { nil } && ms.remote.scheme.starts_with('cx-store') {
		r := store_remote_blob_get(ms.remote, key)
		if is_err_value(r) {
			if svc_err_code(r) == 'cx-err:CXER1121' {
				return cxnet.BlobFetch{}
			}
			return error(svc_err_msg(r))
		}
		return cxnet.BlobFetch{
			found: true
			bytes: store_blob_octets(r)
		}
	}
	if !body {
		mut m := unsafe { ms }
		store_lock_enter(mut m)
		held := store_root_is_blob(ms, key)
		store_lock_exit(mut m)
		return cxnet.BlobFetch{
			found: held
		}
	}
	raw := store_get_blob_local(ms, key) or {
		if err.msg().contains('INTEGRITY') {
			return err
		}
		return cxnet.BlobFetch{}
	}
	return cxnet.BlobFetch{
		found: true
		bytes: raw
	}
}

// store_blob_octets — a get-blob value's octets (store_blob_value's inverse:
// a string for UTF-8 octets, a bytes value otherwise).
fn store_blob_octets(n cx.Node) string {
	if n.is_scalar_node() && n.scalar_kind() == .bytes_type {
		return code.scalar_octets(n, n.scalar_value()).bytestr()
	}
	if n.is_scalar_node() {
		v := n.scalar_node().value
		if v.is_string() {
			return v.string_value()
		}
	}
	return ''
}
