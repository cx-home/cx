module cxnet

// io_carrier_sftp_d_wasm32_emcc.v — the wasm twin: no socket, so no carrier is
// registered and io answers CXER3412 for the scheme (DESIGN-2125 §3.1).

pub fn sftp_io_carrier_register() {}
