module code

// io_read_ahead_chunk is the read-ahead size of a file handle's line reads
// (stdlib_io) and of the native backend's lazy line blocks, which use it
// in every profile — so it lives here, outside stdlib_io_notd_cx_no_pack_io.v,
// which the embed profile (CX_PACKS_OFF: -d cx_no_pack_io) leaves out
// (cx-private#2121 S2 ec5470ef4 read it from native_backend, and cli-embed-dev /
// lib-embed-dev stopped building: 'undefined ident: io_read_ahead_chunk').
const io_read_ahead_chunk = 65536
