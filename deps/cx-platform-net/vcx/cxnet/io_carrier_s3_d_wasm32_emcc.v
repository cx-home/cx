module cxnet

// io_carrier_s3_d_wasm32_emcc.v — the wasm twin: no socket, so no carrier is
// registered and io answers CXER3412 for the scheme (DESIGN-2125 §3.1).

pub fn s3_io_carrier_register() {}
