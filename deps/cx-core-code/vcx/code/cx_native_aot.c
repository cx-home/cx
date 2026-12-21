// cx_native_aot.c — the native tier's linked-function lookup (cx-private#1934
// s2b). A `cx build --native` executable links a table object that defines
// cxn_aot_lookup strongly: it answers the function the training run generated
// for a key (the FNV-1a key native_load computes), or 0. Every other cx binary
// has only this weak default, which answers 0, so native_load goes on to the
// cache and the C compiler. A function, not a registered table: nothing has
// to run before main, and no V global initializer can reset it.
// Hidden (cx-private#1934 start-up): a weak definition the executable exports
// is coalesced by dyld across every loaded image at each launch (2.2 M
// instructions); hidden, the static link still takes the table object's
// strong definitions and OUT exports nothing to coalesce.
#include <stdint.h>
__attribute__((weak, visibility("hidden"))) void* cxn_aot_lookup(uint64_t key) {
	(void)key;
	return 0;
}
/* cxn_aot_seeds: the noted answers the training run generated with
   (name/arity<TAB>seed per line, native_seed_of reads them); none here. */
__attribute__((weak, visibility("hidden"))) const char* cxn_aot_seeds(void) {
	return "";
}
/* cxn_aot_recs: the unit records the training run wrote (identity<TAB>record
   per line, native_rec_take reads them: cx-private#2068); none here. */
__attribute__((weak, visibility("hidden"))) const char* cxn_aot_recs(void) {
	return "";
}
/* cxn_aot_mods: the libraries the training run resolved at run time
   (module key<TAB>text digest per line, native_module_note reads them:
   cx-core-code#358); none here. */
__attribute__((weak, visibility("hidden"))) const char* cxn_aot_mods(void) {
	return "";
}
