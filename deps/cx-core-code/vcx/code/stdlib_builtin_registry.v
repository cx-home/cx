@[has_globals]
module code

import cx

// stdlib_builtin_registry.v — the builtin-dispatch registration hook
// (RULED: D71a on #1591, RS-19, RS-18).
//
// Until D71a, stdlib_dispatch.v's env-free chain named two families that
// belong to a PRODUCT — `smtp_stdlib_builtin` and `imap_stdlib_builtin`,
// cx-platform-mail's — as plain intra-module V calls (sasl, the third, is
// Ring 1 and pure and stays a chain entry of code's own, RULED: D76c).
// A V module is one directory, so the four files that defined them could not
// leave `code` for the repository that owns them (the mail extraction's
// measurement: _gate_evidence/pipeline_xmail/RESULTS.md §1). The ruling turns
// that reference around, the way ring_registry.v turned the Ring-2 packs'
// references around in I3: `code` exposes this registry, a product's own
// init() registers its `*_stdlib_builtin` here, and the chain probes the
// registry at the one position the named calls used to occupy — so `code`
// names no product.
//
// THE KEY IS THE FAMILY. A stdlib builtin name is `<family>-<verb>` (the
// `$smtp-parse-reply` a bundle body calls), and a family is registered once, by the
// module that owns it. The probe reads the name's family and calls THAT
// family's dispatcher and no other, so:
//   - a family nobody registered is never answered by another family's
//     dispatcher: the name falls through the rest of the chain to the
//     name-resolution refusal (`cx-err:CXER0136`, `E_NO_CALLABLE: no callable
//     "<name>"`) — it is refused BY NAME, which is what a binary built without
//     the product gives (the §4 not-in-subset class the profile gate probes);
//   - a family registered twice is REFUSED at registration, never silently
//     shadowed: two modules claiming one family is a build defect, and the
//     registering init() panics naming both the family and the rule.
//
// ORDER. The product calls sat together in the chain (after saml,
// before email) and that is where the probe sits, so every name reaches the
// same dispatcher at the same chain position as before. Within the probe the
// family key makes order immaterial — each name has at most one family — and
// the list below keeps registration order anyway, so
// `stdlib_builtin_families()` reads the families back in the order their
// owners installed them (the mail product registers smtp, then imap: the
// pre-D71a chain order).
//
// LIFECYCLE. Write-once at init, like ring_registry.v: V runs an imported
// module's init() first, so `code`'s own init() makes the containers live
// before any product's init() registers, and no evaluation starts before
// every init() has run. Read-only thereafter; no worker synchronizes.

// StdlibBuiltin is the env-free dispatcher shape every `<family>_stdlib_builtin`
// already has: answer the call, or `none` for a name the family does not own.
pub type StdlibBuiltin = fn (name string, args []cx.Node) ?cx.Node

__global (
	g_stdlib_builtin_families []string
	g_stdlib_builtin_by_family map[string]StdlibBuiltin
)

// stdlib_builtin_registry_init makes the containers live. Called from `code`'s
// init() beside ring_registry_init, before any product's init() registers.
fn stdlib_builtin_registry_init() {
	// _vinit made both live; empty them in place, allocating nothing (cx-private#2068)
	g_stdlib_builtin_families.clear()
	g_stdlib_builtin_by_family.clear()
}

// register_stdlib_builtin installs `f` as the dispatcher for every builtin
// name `<family>-…`. Called from the owning module's init() (or a registrar it
// calls). Refuses, by name: an empty family, a family containing `-` (it
// could never be a name's first segment), and a family already registered.
pub fn register_stdlib_builtin(family string, f StdlibBuiltin) ! {
	if family == '' {
		return error('register_stdlib_builtin: an empty family names no builtin (RULED: D71a)')
	}
	if family.contains('-') {
		return error('register_stdlib_builtin: family `${family}` contains `-`; a family is the segment of a builtin name before its first `-` (RULED: D71a)')
	}
	if family in g_stdlib_builtin_by_family {
		return error('register_stdlib_builtin: family `${family}` is already registered; one module owns a family (RULED: D71a)')
	}
	g_stdlib_builtin_families << family
	g_stdlib_builtin_by_family[family] = f
	ring2_pack_note_families([family])
	// a kept route read the family as unregistered (cx-core-code#383 P2)
	builtin_route_clear()
}

// stdlib_builtin_families answers the registered families in registration
// order — what this binary's products installed.
pub fn stdlib_builtin_families() []string {
	return g_stdlib_builtin_families.clone()
}

// registered_stdlib_builtin is the chain's probe: the name's family, then that
// family's dispatcher, or `none` when no module registered the family.
fn registered_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if g_br_probe {
		g_br_reg_probes++
	}
	i := name.index_u8(`-`)
	if i <= 0 {
		return none
	}
	if f := g_stdlib_builtin_by_family[name[..i]] {
		return f(name, args)
	}
	return none
}
