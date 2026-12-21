module code

// cx_wasm_build_version (cx-private#2053; wasm builds only, so the native
// libcx's ABI surface does not change): the native cx's own version headline
// for the tree that built this bundle — v<VERSION>-dev+<sha> on a dev tree,
// the bare tag on a release build — stamped by build_libcx_wasm.sh from the
// front door's CX_BUILD_VERSION. Empty when the build was not handed one;
// cxlib.version() then falls back to cx_version(), the semver identity alone
// (#984). The answer is a malloc'd copy the caller releases through cx_free.
const cx_wasm_build_version_str = $d('cx_build_version', '')

@[export: 'cx_wasm_build_version']
pub fn cx_wasm_build_version() &char {
	return code_c_string(cx_wasm_build_version_str)
}
