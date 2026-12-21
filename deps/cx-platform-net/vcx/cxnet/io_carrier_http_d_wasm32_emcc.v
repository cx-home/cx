module cxnet

// io_carrier_http_d_wasm32_emcc.v — the wasm twin: no socket, so no carrier is
// registered and io answers CXER3412 for http:// and https:// (DESIGN-2125 §3.1).

pub fn http_io_carrier_register() {}
