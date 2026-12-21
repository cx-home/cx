module picoev

// raise_open_file_limit: Windows has no RLIMIT_NOFILE (a socket is a HANDLE,
// bounded by the system, not a per-process soft limit) — nothing to lift.
fn raise_open_file_limit() {}
