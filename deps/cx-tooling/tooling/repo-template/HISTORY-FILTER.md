# The history filter — creating &lt;REPO&gt; from `cx-private`'s history

RULED: RS-12 (extraction, top-down and quietest first). This recipe is one step
of it: turning the paths `registry/repos.cxd` allocates to a repository into a
repository with those paths' history and nothing else.

The path list is not written by hand. `scripts/repo_paths.cx` in `cx` emits it,
by the same first-match rule `scripts/repos_allocation_gate.cx` applies, so the
filter and the gate can never disagree about where a file lands.

## 1 — The path list

```sh
cd /path/to/cx-private
cx --allow-all scripts/repo_paths.cx <REPO> --with-history > /tmp/<REPO>.paths
```

`--with-history` adds the paths the live files **used to** have, derived per
file with `git log --follow`. Those paths no longer exist, so no allocation
rule can name them and `repos.cxd` alone cannot produce them — and without them
`git filter-repo` silently truncates a file's history at its last rename. The
sso extraction found exactly two (`spec/03-approved/std-lib/sso.md` <!-- spec-path-ok: the path the file used to have --> and
`conformance/stdlib/sso.cxd`, both from the #1427 ring move); without them the
spec's and the corpus's history stopped there, and a truncated history is not a
failure anyone sees.

**Read the list before you use it.** The program prints, on stderr, each former
path beside the live path `--follow` derived it from. `--follow` can chase a
rename between two files that merely have the same content: measured on this
tree, `examples/platform/sso/deployment/expected.txt` follows back to
`spec/misc/.gitkeep` at similarity 100. A wrong entry carries an unrelated
file's history into the new repository, which is why the list is reviewed
rather than piped.

## 2 — The filter

`git filter-repo` refuses to run in a repository with a remote or with
uncommitted work, by design, so it runs in a **bare clone** and never in the
working checkout.

```sh
git clone --bare --no-local /path/to/cx-private /tmp/<REPO>.git
cd /tmp/<REPO>.git

# Decide what history comes: branches and tags are dropped unless they are
# wanted, and that is the integrator's call, not the filter's default.
git for-each-ref --format='%(refname)' refs/heads refs/tags \
  | grep -v '^refs/heads/release/0.18$' \
  | xargs -n1 git update-ref -d
git remote remove origin 2>/dev/null || true

git filter-repo --force --paths-from-file /tmp/<REPO>.paths
```

`--paths-from-file` takes one path per line and keeps every commit that touched
one of them, rewriting the rest away. What survives is the file content
unchanged and the commits that produced it.

## 3 — Proving the filter lost nothing

Three readings, every time. A filter that quietly dropped a file looks exactly
like a filter that worked.

```sh
# a. the tree at HEAD is exactly the list, and nothing else
git -C /tmp/<REPO>.git ls-tree -r --name-only HEAD | sort > /tmp/after.txt
cx --allow-all scripts/repo_paths.cx <REPO> | sort > /tmp/want.txt
diff /tmp/want.txt /tmp/after.txt

# b. every blob is byte-for-byte what it was
while read -r p; do
  a=$(git -C /path/to/cx-private cat-file blob "origin/release/0.18:$p" | shasum -a 256 | cut -d' ' -f1)
  b=$(git -C /tmp/<REPO>.git    cat-file blob "HEAD:$p"                 | shasum -a 256 | cut -d' ' -f1)
  [ "$a" = "$b" ] || echo "DIFFERS: $p"
done < /tmp/want.txt

# c. the object store is sound
git -C /tmp/<REPO>.git fsck --strict
```

## 4 — The skeleton

Copy `tooling/repo-template/` in (see its `README.md`), replace `<REPO>`,
`<ROLE>`, `<MODULE>` and `<WHAT IT IS>`, copy `scripts/deps_pins.cx` and
`scripts/deps_sync.cx` into `tooling/`, fill `deps.cxd`, create the labels, and
push.

## 5 — After the filter

The extraction is not finished when the repository exists. `registry/repos.cxd`
still allocates those paths from a tree that no longer holds them, the union in
`cx` has to pin the new repository, and the steps that graded those files in
`cx` either move with them or are recorded as not having moved. RS-12: each
step ends on a green union.
