/* cx_native_gc_unit.h — the native unit native_linkage_test.v drives (its own
 * translation unit, compiled by cc apart from the V driver and linked with it:
 * the shape of an emitted def). Modes: see cx_native_gc_unit.c. */
#ifndef CX_NATIVE_GC_UNIT_H
#define CX_NATIVE_GC_UNIT_H
int cxn_frames(int rounds);                      /* rule 1 on the calling thread: refs only in C locals across collections; returns bad */
int cxn_threads(int attach, int n);              /* rule 1 + 4 on n native pthreads (attach 0 = RED: no registration); returns bad */
int cxn_stores(int gated, void* frame, void* a, void* b, int n, int steps); /* rule 2: refs moved between a V struct and two V arrays of n, steps rounds; returns bad */
int cxn_stores_mt(int gated, void** frames, void** as, void** bs, int n, int steps, int k); /* rule 2 under k attached mutator threads, each on its own containers; returns the sum of bad */
long cxn_loop(long iters, volatile int* done);   /* rule 3: a loop with no runtime call; returns the iteration at which *done became set (-1 never) */
#endif
