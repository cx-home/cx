module cxnet

import code {
	ring2_builtin_register,
	ring2_impure_register,
}

// stdlib_s3_register.v — cx-platform/s3's registration (DESIGN-2125 §3.1,
// piece P4; https://github.com/cx-home/cx-private/issues/2125). The module
// ships in cx-platform-net beside ftp and sftp — the third instantiation of
// file_surface.md — and registers with net's own registrar, as they do; it
// leaves io's s3:// carrier to io_carriers_install (io_carriers.v), linked
// by need (cx-private#2125 P10X).

// s3_gated_prims — every builtin of the family, each charging `net` at its
// own effect point (security.md §2.1).
pub const s3_gated_prims = ['s3-list', 's3-stat', 's3-get', 's3-put', 's3-rename', 's3-delete',
	's3-mkdir']

pub fn s3_ring2_register() {
	ring2_impure_register(s3_gated_prims)
	ring2_builtin_register(s3_stdlib_builtin, 's3')
	// io's s3:// carrier: io_carriers_install (io_carriers.v), linked by need
	// (cx-private#2125 P10X)
}

pub fn s3_capability_gated_prims() map[string]string {
	mut t := map[string]string{}
	for n in s3_gated_prims {
		t[n] = 'net'
	}
	return t
}
