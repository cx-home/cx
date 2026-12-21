module code

// chan_park.c.v — V-side wiring of cx_park.c (cx-core-code#133).

#include "cx_park.c"

fn C.cx_park_ok() int
fn C.cx_park_wait(word &u32, expect u32, timeout_ns u64)
fn C.cx_park_wake(word &u32)
