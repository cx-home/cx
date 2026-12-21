module code

import cx

// The wasm build has no C compiler and no shared libraries to load: the
// native backend (native_backend_notd_wasm32_emcc.v) is off and every compiled def
// stays on its compiled tree.

const native_off = true

const native_trace = false

// no training run in the wasm build: no image to sign definitions into
const native_train = false

struct NativeSlot {}

fn native_try(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, args []cx.Node, prog &ProgramState, cenv &MatchEnv) ?cx.Node {
	return none
}

// native_declined: the wasm build answers no call natively
fn native_declined(cd &CompiledDef) bool {
	return true
}

// native_nest_defers: no nested unit runs natively in the wasm build
fn native_nest_defers(ncd &CompiledDef, n &CN, ds &Scope) bool {
	return false
}

fn native_try_hosted(cd &CompiledDef, ds &Scope, mut env MatchEnv) ?cx.Node {
	return none
}

fn native_note(cd &CompiledDef, v cx.Node) {}

fn native_refuse_prefix(cd &CompiledDef) {}

fn native_tr(s string) {}

// no native code in the wasm build: CX_NATIVE_STRICT (cx-private#2045) is off
const native_strict_on = false

const native_strict_top = false

fn native_fall_form(what string, why string) {}

fn native_fall_cd(cd &CompiledDef, why string, env &MatchEnv) {}

fn native_top_why(cd &CompiledDef) string {
	return 'ran on the walker'
}

fn native_fall_walk(why string, env &MatchEnv) {}

fn native_train_sign(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, args []cx.Node, prog &ProgramState, cenv &MatchEnv) {}

fn native_train_sign_hosted(cd &CompiledDef, ds &Scope, mut env MatchEnv) {}

pub fn native_runs() u64 {
	return 0
}

// native_gen_install: no native tier here, so no generator to install
// (cx-private#2008; code_fill_every calls it in the kit, never wasm32_emcc).
fn native_gen_install() {}

// no image in the wasm build: an impure def never runs native (cx-private#2047)
const native_aot = false

// native_heat_at_force: no native tier here, the heat line holds (module_def_heat)
const native_heat_at_force = false

fn native_gen_live() bool {
	return false
}

// native_impure_compiles: the wasm build compiles no impure def
const native_impure_compiles = false

// no image here, so no library text it was built from (cx-core-code#358)
fn native_module_note(key string, digest string) {}

fn native_aot_stale() bool {
	return false
}

fn native_train_eff_unsigned(cd &CompiledDef) bool {
	return false
}

fn native_train_sign_eff(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, args []cx.Node, mut env MatchEnv) {}

// SignSlot: no codesign on this target (cx-private#2088's sign slots)
pub struct SignSlot {}

pub fn sign_slot_take() SignSlot {
	return SignSlot{}
}

pub fn (mut s SignSlot) release() {}

// native_lblk_buf: the fused line join's block (cx-private#2121 P4); the wasm
// build runs no native code, so io_line_block's grown block is zeroed
fn native_lblk_buf(n int, lazy bool) []u8 {
	return []u8{len: n}
}

// native_programs_dropped: no native tier here (cx-core-code#400)
pub fn native_programs_dropped() {}

// native_loader_queued_peak: no native tier here (cx-core-code#400)
pub fn native_loader_queued_peak() int {
	return 0
}
