// cx_fa_probe.c — https://github.com/cx-home/cx-core-code/issues/339 S3b: the fused
// group-by's hashed scan hashes a chunk's codes first, then probes each row with
// the slot of a row fa_pf_dist ahead asked for — the slot's cache line is on its
// way while the rows before it are probed (a table of millions of groups misses
// on nearly every probe: g10's FaTable find was 21.1 % of the query at one core).
// tcc has no __builtin_prefetch: there the ask is nothing.
static inline void cx_fa_prefetch(const void* p) {
#if defined(__TINYC__)
	(void)p;
#else
	__builtin_prefetch(p, 0, 3);
#endif
}
