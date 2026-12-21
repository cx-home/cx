#!/usr/bin/env bash
# check-contract-revision (#1272, RULED: 1272-a1) — the §1.2 feature runtime
# contract carries a REVISION, and this gate is what keeps it honest.
#
# Why it exists. `package.cxd`'s `[compatibility]` block is specified (§2) as
# "the XAP spec revision + toolchain floor the package validates against", and
# until #1272 nothing wrote it and nothing read it. So when #1210 HC-1 changed
# §1.2 — every entry point takes the deployment context `$host` instead of a
# bare store handle — a feature packaged against the OLD contract installed
# clean and failed at its first read, at runtime, in the deployment. The floor
# now exists and is compared at install and at boot. The floor is only worth
# what its identifier is worth, and an identifier a human remembers to bump is
# worth nothing: hence this gate.
#
# What it refuses, in one sentence: a tree whose §1.2 normative body has moved
# without the author saying WHICH KIND of move it was.
#
# Two acknowledgments are admissible, both visible in the diff:
#
#   * BUMP — `contract-revision: N+1`, a new history row saying what broke, and
#     the new `body=` fingerprint. Use it when a module built against N would
#     fail against this tree (the normative bump rule, spec §1.2).
#   * RE-PIN — the same N, the new `body=` fingerprint. Use it for an editorial
#     change that breaks no module (a typo, a reflow, a clarifying sentence).
#
# The gate cannot decide which one a diff is; nothing can. What it can do is
# refuse SILENCE, which is the failure mode that produced #1272: a contract
# change nobody recorded, in a block nobody read.
#
# It also checks the DERIVED half. The revision reaches the binary through a
# generated V constant (vcx/xap/xap_contract_revision.v), because the
# binary cannot read spec/ at runtime and "version = derive, never multiply" is
# absolute here: the spec declaration is the source, the V file is generated
# from it, and a drift between them is a red — the same shape as docs/llm and
# its docs-check gate. `make contract-revision-regen` regenerates it.
set -euo pipefail
cd "$(dirname "$0")/.."

spec=spec/03-approved/xap/xap_feature_distribution_market.md
gen=vcx/xap/xap_contract_revision.v

# The toolchain VERSION (cx-platform-xap#7). This repository carries no VERSION
# of its own — the front door's repo-root VERSION is the single source of truth
# (AGENTS.md rule 5) — so it is read, in order, from: CX_FRONT_DOOR_ROOT/VERSION
# (the front door that builds this pin says where it is); the front door this
# checkout sits in as deps/cx-platform-xap (../../VERSION beside ../../deps.cxd);
# a VERSION at this repository's root (a pre-split tree); and last the cx this
# gate runs with (`$CX_BIN --version`, `cx v<VERSION>-dev+<sha>` read back to
# <VERSION>). None of them is a named refusal, never an empty compare.
cx_version_of() {
	if [ -n "${CX_FRONT_DOOR_ROOT:-}" ] && [ -f "$CX_FRONT_DOOR_ROOT/VERSION" ]; then
		tr -d '[:space:]' < "$CX_FRONT_DOOR_ROOT/VERSION"; return
	fi
	if [ -f ../../VERSION ] && [ -f ../../deps.cxd ]; then
		tr -d '[:space:]' < ../../VERSION; return
	fi
	if [ -f VERSION ]; then
		tr -d '[:space:]' < VERSION; return
	fi
	if [ -n "${CX_BIN:-}" ] && [ -x "${CX_BIN}" ]; then
		"$CX_BIN" --version 2>/dev/null | head -1 | sed -n 's/^cx v\([0-9][0-9A-Za-z.]*\(-pre\.[0-9][0-9]*\)\{0,1\}\).*/\1/p'; return
	fi
}
fail=0

say() { printf '%s\n' "$*"; }
red() { say "check-contract-revision: $*"; fail=1; }

[ -f "$spec" ] || { say "check-contract-revision: FAILED — $spec is missing"; exit 1; }

# ── 1. the declaration ───────────────────────────────────────────────────────
n="$(sed -n 's/^contract-revision: *\([0-9][0-9]*\) *$/\1/p' "$spec" | head -1)"
if [ -z "$n" ]; then
	red "FAILED — $spec declares no \`contract-revision: N\` line (spec §1.2)."
	exit 1
fi

# ── 2. the normative body, and its fingerprint ───────────────────────────────
# The body is everything from the line AFTER the `body=` fenced block to the
# line before the next section heading. The declaration block itself — the
# revision, the bump rule, the history table, the fingerprint — is meta and is
# excluded on purpose: it must be editable (a new history row!) without the
# fingerprint chasing its own tail.
body="$(awk '
	/^### §1\.2\./        { inside = 1; next }
	inside && /^#{2,3} /  { inside = 0 }
	inside && /^body=sha2-256:/ { started = 1; next }
	inside && started     { print }
' "$spec")"
if [ -z "$body" ]; then
	red "FAILED — could not read §1.2's normative body from $spec (is the \`body=\` pin still inside the section, before the prose?)."
	exit 1
fi

# shasum is present on macOS and on the Linux images the gate runs on; sha256sum
# is the Linux spelling. Either yields the same hex.
if command -v shasum >/dev/null 2>&1; then
	got="$(printf '%s\n' "$body" | shasum -a 256 | awk '{print $1}')"
else
	got="$(printf '%s\n' "$body" | sha256sum | awk '{print $1}')"
fi
pinned="$(sed -n 's/^body=sha2-256:\([0-9a-f]\{64\}\) *$/\1/p' "$spec" | head -1)"
if [ -z "$pinned" ]; then
	red "FAILED — $spec carries no \`body=sha2-256:<hex>\` fingerprint beside the declaration (spec §1.2)."
elif [ "$pinned" != "$got" ]; then
	red "FAILED — §1.2's normative body has MOVED and nothing in the diff says what kind of move it is.

  pinned  sha2-256:$pinned
  actual  sha2-256:$got
  current contract-revision: $n

  Decide, and record the decision (spec §1.2, RULED: 1272-a1):
    * a module built against $n would FAIL against this tree  ->  bump to $((n + 1)),
      add the history row saying what broke, and pin the new fingerprint;
    * every such module still works (editorial)               ->  keep $n and
      pin the new fingerprint.
  Either way the fingerprint is re-pinned with:  make contract-revision-repin
  (which is the deliberate line in the diff that records the decision)."
fi

# ── 3. the derived half ──────────────────────────────────────────────────────
if [ ! -f "$gen" ]; then
	red "FAILED — $gen is missing; run: make contract-revision-regen"
else
	vn="$(sed -n 's/^pub const xap_contract_revision = \([0-9][0-9]*\) *$/\1/p' "$gen" | head -1)"
	if [ -z "$vn" ]; then
		red "FAILED — $gen declares no \`pub const xap_contract_revision = N\`; run: make contract-revision-regen"
	elif [ "$vn" != "$n" ]; then
		red "FAILED — the compiled revision DRIFTED from the spec: $gen says $vn, $spec says $n. The spec is the source; run: make contract-revision-regen"
	fi
	# The toolchain half of [compatibility] is generated too, for a reason worth
	# stating: `v test` builds carry no -d cx_version, so reading the build
	# define here would stamp one value into a sealed manifest under the eval
	# lane and another under the shipped binary.
	tv="$(cx_version_of)"
	if [ -z "$tv" ]; then
		red "FAILED — no VERSION to compare the compiled toolchain stamp against: run from the front door (CX_FRONT_DOOR_ROOT, or this checkout as its deps/cx-platform-xap) or pass CX_BIN=<a cx>"
	fi
	gv="$(sed -n "s/^pub const xap_contract_toolchain = '\\(.*\\)' *$/\\1/p" "$gen" | head -1)"
	if [ -n "$tv" ] && [ "$gv" != "$tv" ]; then
		red "FAILED — the compiled toolchain stamp DRIFTED from VERSION: $gen says '$gv', VERSION says '$tv'; run: make contract-revision-regen"
	fi
fi

if [ "$fail" -ne 0 ]; then
	exit 1
fi
say "check-contract-revision: OK — §1.2 contract-revision $n, body fingerprint matches, $gen agrees."
