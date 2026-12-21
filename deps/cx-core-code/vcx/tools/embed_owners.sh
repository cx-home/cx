#!/bin/sh
# embed_owners.sh DEPS_ROOT [VPATH_DIR...] — the repository each embedded module's text comes from
# (https://github.com/cx-home/cx-private/issues/2166), for vcx/Makefile's CX_EMBED_OWNERS stamp, which
# `cx version --embedded` prints beside each module's sha256.
#
# A module is embedded where its repository registers it:
#   code.register_bundled_embed('<module>', $embed_file('<path>'))
# from a product's own V module (DEPS_ROOT/<repo>/vcx/..., path relative to it: '../../stdlib/store.cx')
# or from the front door's (VPATH_DIR, path through its deps/: '../../deps/<repo>/stdlib/x.cx'). V keeps
# no absolute path of an embedded file, so the owner is read here, at build time: the `deps/<repo>/`
# the embed path names, else the DEPS_ROOT checkout the registering file lies in. Test files register
# fixtures, not the build's modules, and are skipped.
#
# Prints `<module>:<repo>` pairs, sorted, comma-joined, on one line (empty when nothing registers).
root=$1
[ -n "$root" ] || exit 0
shift
for d in "$root"/*/vcx "$@"; do
	[ -d "$d" ] || continue
	grep -rHo --include='*.v' "register_bundled_embed('[^']*', *\$embed_file('[^']*')" "$d" 2>/dev/null
done | grep -v '_test\.v:' | awk -v root="$root/" '
{
	i = index($0, ":register_bundled_embed(")
	file = substr($0, 1, i - 1)
	rest = substr($0, i + 1)
	split(rest, q, "\047")
	name = q[2]; path = q[4]
	repo = ""
	if (match(path, /(^|\/)deps\/[^\/]+\//)) {
		seg = substr(path, RSTART, RLENGTH)
		sub(/^\/?deps\//, "", seg); sub(/\/$/, "", seg)
		repo = seg
	} else if (index(file, root) == 1) {
		seg = substr(file, length(root) + 1)
		sub(/\/.*/, "", seg)
		repo = seg
	}
	if (name != "" && repo != "") print name ":" repo
}' | sort -u | paste -sd, -
