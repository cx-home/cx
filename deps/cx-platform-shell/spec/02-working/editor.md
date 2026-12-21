# `cx-platform/editor` — view, comment on and safely edit a CX document, alone or together

```cx
[module-meta name=editor ring=none group=platform tier=basic status=new
  [standard ref='RFC 3339' title='Date and Time on the Internet: Timestamps (every time= attribute)']
  [standard ref='FIPS 180-4' title='Secure Hash Standard (SHA-256, the address of every version and node)']]
```

**Status:** DRAFT, 2026-10-24, written from `design/vision.md` (rulings 1–12
taken 2026-10-24). It supersedes `spec/workbench.md`, keeping its addresses, sidecar,
journal, comment shape, safe-modification checks, stability contract and error
band, and closing the seven holes `design/vision.md` §12 lists. It adds what
that spec did not have: roles, the three ways in, live collaboration, the
paid tiers, the agent model, the integration map and the completeness
checklist. The corpus (`conformance/editor.cxd`) is written before the
implementation; `status=new` flips to `current` in the commit that lands it.

**Convention:** every claim is a numbered sentence, cited `§n.m`. MUST, MUST
NOT and MAY are normative. §8 says which sentences are frozen. Output roots
and child names carry the prefix `ed:`; error symbols the prefix `E_ED_`
(§8.6 and ruling R-1 on the registry row).

**Plain words:** "the document" is the CX document being edited; "a node" is
one element or attribute of it; "a version" is the document at one address;
"the feed" is the store's change feed; "the editor" is this feature.

---

## 1. Scope

- **§1.1** The editor is one feature of the shell (`design/vision.md` §4): a
  package `cx-platform/editor` with the verbs of §3, loaded by pin. It never
  imports the shell (vision ruling 8) so a domain xap can pin it alone.
- **§1.2** It is a consumer of verbs cx already ships, not a new system
  feature: identity is `cx canonical` and `cx hash`, selection is CXPath
  (`cx select`), comparison is `cx diff --format=json` reshaped per §3.9,
  validation is `cx validate`, and the file is written by `cx fmt --data`
  (RULED 1451-b). It adds no language construct and no store machinery.
- **§1.3** Three roles, decided by grants (§2), on one feature: a **viewer**
  reads; a **commenter** reads and comments; an **editor** reads, comments and
  edits. There is no separate viewer product.
- **§1.4** Every verb's output is a CX document (§3.4), so the web surface, the
  terminal and an agent compose on the same documents (vision §4.1 seam 5).
- **§1.5** Two tiers, one feature, no format cliff: the **file tier** (one
  document in one file, the editor's own records in a sidecar beside it, §4)
  and the **store tier** (the document in a cx store, comments as puts, the
  journal as the store's history, presence and live changes over the feed,
  §7). A document moves from one to the other by `cx store put`; its address
  does not change.
- **§1.6** The people it is for, in order: the reviewer, approver and domain
  expert who never opens a text editor; the operator; the agent acting for one
  of them and the person reviewing that agent (vision §2).
- **§1.7** Not in this feature: a text editor for cx source (that is the LSP
  and the editor extension); rendering choices by data shape (workbench#2, a
  later feature over this one); formats other than CX (convert with
  `cx --from=…` first).

## 2. Roles and grants

- **§2.1** The grants are capability names the kernel's PEP checks on every
  verb: `editor:view`, `editor:comment`, `editor:edit`, `editor:admin`. Each
  implies the ones before it. `admin` grants and revokes the other three on
  one document or one store.
- **§2.2** At the file tier the operating-system user holds all four on every
  file they can read and write; the output says so with `attested=false` on
  every root (§4.8). At the store tier a grant is a store grant to a principal
  (DID), attested, and every root carries `attested=true` and `principal=`.
- **§2.3** A verb refused by grant answers `ed:refusal` with `E_ED_DENIED` and
  names the grant it needed; the refusal is itself readable by anyone who can
  reach the document, so a viewer learns what they cannot do rather than
  seeing a blank.
- **§2.4** An agent is a principal like any other, invited by delegation
  (xap §22) and attenuated to `editor:comment` or to `editor:edit` without
  alias advance (§9.3); the editor never special-cases an agent.

## 3. Command grammar and output shapes

- **§3.1** The grammar is `cx shell editor <verb> <doc> [--at <address>]
  [<verb options>]`; under a domain xap the same verbs are the feature's
  command defs with the same names and options. `<doc>` is a file path at
  the file tier and a store URL or a store-relative name at the store tier.
- **§3.2** The verbs:

| Verb | Role | Writes | Output root |
|---|---|---|---|
| `open` | view | sidecar (file tier) | `ed:session` |
| `show` | view | nothing | `ed:node` |
| `find` | view | nothing | `ed:matches` |
| `history` | view | nothing | `ed:history` |
| `diff` | view | nothing | `ed:diff` |
| `presence` | view | nothing | `ed:presence` |
| `watch` | view | nothing | a stream of `ed:event` |
| `comment` | comment | a comment | `ed:comments` |
| `edit` | edit | the document and the journal, only with `--commit` | `ed:proposal` |
| `grant` | admin | the grant table (store tier) | `ed:grants` |

- **§3.3** `--at` accepts a node path (§3.5), a node address (§3.6) or a CXPath
  expression; a CXPath MUST match exactly one node (`E_ED_AT_NO_MATCH`,
  `E_ED_AT_AMBIGUOUS`). Output always carries the resolved node path, never
  the CXPath typed.
- **§3.4** Standard output is exactly one CX document whose root is the one
  §3.2 names, or `ed:refusal`; `watch` writes one `ed:event` document per
  line. Every root carries `surface=1`, `doc=` (the address of the version
  the verb ran against), `tier=file|store` and `attested=`. The exit status
  is 0 for done, 1 for a refusal (the `ed:refusal` is on standard output), 2
  for a usage error.
- **§3.5 Node paths are CXPath's positional form.** `/` is the root element;
  `/*[i]` is the root's i-th element child counting from 1 over element
  children only; steps repeat (`/*[2]/*[1]`); a final `/@name` names an
  attribute of the element reached (`/*[2]/*[1]/@sku`). This is exactly what
  `cx select` accepts, so a client never needs a second path grammar.
  (Closes vision §12 hole 1; `spec/workbench.md` §2.3's `/2/1` is retired.)
- **§3.6** A document address is `sha2-256:` + the lowercase hex SHA-256 of
  its strict canonical bytes, the value `cx hash` prints. A node address is a
  document address followed by a node path. A node's **content address** is
  the address of the element it names taken as a standalone document (for an
  attribute path, the owning element's). A node path is valid only against
  the version it was resolved in; its content address carries it across
  versions (§5.4, §6.5).
- **§3.7 `ed:node`** (the `show` output). On the document
  `[order id=o-1041 [customer 'Ada Lovelace'] [lines [line sku=A-7 qty=2 ship=2026-10-20]]]`
  (address `sha2-256:79a1f636e2150adb1dc432f45f35dde1d0041bd7292b872128739837877ea661`,
  as `cx hash` prints it), `show order.cx --at '/*[2]/*[1]'` prints:

```cx
[ed:node surface=1 tier=file attested=false
  doc=sha2-256:79a1f636e2150adb1dc432f45f35dde1d0041bd7292b872128739837877ea661
  path='/*[2]/*[1]' name=line
  on=sha2-256:2a63d766a79794b72128ad81e98136690800c1e1693dc45123725e96ee4e4880
  [ed:attr name=sku value=A-7]
  [ed:attr name=qty value=2]
  [ed:attr name=ship value=2026-10-20]
  [ed:comments count=0]]
```

  With `--depth n` (default 1) element children appear as `ed:child`
  stubs (`path=`, `name=`, `on=`, `children=` count); text content appears as
  one `ed:text` child; comments on the node appear under `ed:comments` as
  `ed:comment` (§5.1) with `state=` (§5.4).
- **§3.8 `ed:matches`** (`find <doc> <cxpath>` or `find <doc> --text <s>`):
  `ed:match` children in document order, each with `path=`, `name=` and
  `on=`, and `count=` on the root.
- **§3.9 `ed:diff`** (`diff <doc> [<from>] [<to>]`, default the head's parent
  and the head). The editor reshapes `cx diff --format=json` into CX, one
  `ed:change` per entry: `kind=` is the kind `cx diff` emits
  (`attribute-added`, `attribute-changed`, `attribute-removed`,
  `body-changed`, `element-added`, `element-removed`), `path=` is `cx diff`'s
  name-based path (`/order/lines/line[2]/@qty`) converted to the positional
  form of §3.5 so a client has one path grammar, and `before=` / `after=` are
  the values or, for an element, the subtree as a child. On the order of §3.7
  and the same order with `qty` 2 → 3 (address
  `sha2-256:2c5b0416d6ddc6526304bc83c0fd5ff16649a7ad871f0899e30f0982177702d8`,
  as `cx hash` prints it):

```cx
[ed:diff surface=1 tier=file attested=false
  from=sha2-256:79a1f636e2150adb1dc432f45f35dde1d0041bd7292b872128739837877ea661
  to=sha2-256:2c5b0416d6ddc6526304bc83c0fd5ff16649a7ad871f0899e30f0982177702d8
  [ed:change kind=attribute-changed path='/*[2]/*[1]/@qty' before=2 after=3]]
```

  (Closes vision §12 hole 2. A core gap for `cx diff --format=cx` MAY retire
  the reshape later; the `ed:diff` shape does not change.)
- **§3.10 `ed:history`**: the journal (§4.5) as `ed:version` entries, oldest
  first, each with `doc=`, `parent=`, `origin=`, `author=`, `time=` and, for
  `origin=edit`, the `ed:edit` applied (§6.1).
- **§3.11 `ed:presence`** (store tier; at the file tier an empty root with
  `tier=file`): one `ed:here` per principal with the document open, carrying
  `principal=`, `role=`, `at=` (the node path they last showed or edited, or
  absent) and `since=`.
- **§3.12 `ed:event`** (`watch`): one per line, `kind=` one of `opened`,
  `closed`, `moved` (presence), `commented`, `committed`, `conflict`,
  `granted`, `revoked`; `principal=`, `time=`, `path=` where it applies, and
  `doc=` the head after the event. `watch` runs until the client closes it;
  on the web surface it is the SSE stream the page subscribes to.
- **§3.13** Diagnostics for a human MAY go to standard error; no information a
  client needs appears only there.

## 4. The file tier: sidecar and journal

- **§4.1** The sidecar of `<file>` is `<file>.ed/` beside it: `versions/<hex>.cx`
  (the canonical text of every version seen), `comments/<hex>.cx` (every
  comment, by its own address), `grants.cx` (absent at the file tier unless
  the OS user writes one) and `journal.cx` (§4.5).
- **§4.2** The file is the working copy of the head; the head is the version the
  journal's last `ed:version` names.
- **§4.3** Only a committed edit writes the file; every other verb leaves it
  byte-identical.
- **§4.4** When the file's address differs from the head, the file has drifted:
  read verbs run against the file as it is and carry `drift=true`;
  `edit --commit` refuses with `E_ED_DRIFT`; `open` adopts the file as a new
  version with `origin=external`.
- **§4.5** The journal is one CX document `[ed:journal surface=1 …]` whose
  children are `ed:version` entries appended and never rewritten, each with
  `doc=`, `parent=` (absent on the first), `origin=` (`open`, `edit`,
  `external`, `restore`), `author=`, `time=`, and for `origin=edit` the
  `ed:edit` applied.
- **§4.6 Replay** is the correctness property: applying each `origin=edit`
  entry's `ed:edit` to its `parent=` MUST yield exactly its `doc=`, so the
  journal alone reproduces every address. `open` verifies it and refuses a
  journal that fails with `E_ED_SIDECAR`.
- **§4.7** Deleting the sidecar loses history and comments and never the
  document.
- **§4.8** The author is `--author`, else `CX_EDITOR_AUTHOR`, else the OS
  user; at the file tier it is a claim, and every root says `attested=false`.
- **§4.9** The file tier has no presence and no feed; `presence` answers an
  empty root and `watch` answers only this process's own events. Two
  processes editing one file serialize through §6.4 and §6.5, never merge.
- **§4.10** A file holding more than one top-level document is refused with
  `E_ED_MULTIDOC` (lifted by `--doc <n>` later; §10.3).

## 5. Comments

- **§5.1** A comment is a CX document, root `ed:comment`, attributes `surface`,
  `on`, `doc`, `path`, `author`, `time`, optional `reply-to`, and exactly one
  `ed:body` child. On the order of §3.7, a comment on its one `line`:

```cx
[ed:comment surface=1
  on=sha2-256:2a63d766a79794b72128ad81e98136690800c1e1693dc45123725e96ee4e4880
  doc=sha2-256:79a1f636e2150adb1dc432f45f35dde1d0041bd7292b872128739837877ea661
  path='/*[2]/*[1]' author=ada time=2026-10-06T23:59:00Z
  [ed:body 'The ship date contradicts the contract annex.']]
```

- **§5.2** `on=` is the content address of the node and is the comment's key;
  `doc=` and `path=` record where it was made.
- **§5.3** A comment is stored under its own address and never rewritten.
  Editing or retracting a comment is a new comment with `supersedes=` naming
  the old one (basic tier, §10.1); the old one stays and `show` lists only the
  newest of a chain unless `--all`.
- **§5.4** A comment applies to every node, in any version, whose content
  address equals its `on=`; `show` marks it `state=current` (made on the
  shown version) or `state=carried` (reached by content equality from another
  version).
- **§5.5** `comment --orphans` lists comments whose `on=` no node in the head
  has, `state=orphaned`. **A reply is never an orphan by that test**: a reply's
  `on=` is a comment address (§5.6), so a reply is orphaned only when the
  comment it answers is. (Closes vision §12 hole 4.)
- **§5.6** A reply is a comment with `reply-to=` and `on=` both naming the
  comment answered; a thread is comments on comments.
- **§5.7** A comment never enters the document: adding, listing, superseding
  or orphaning comments leaves the document's bytes and address unchanged.
- **§5.8** Concurrency: two comments on one node from two principals are two
  independent puts and never conflict (§7.4).

## 6. Safe modification

- **§6.1** An edit is one operation at one node of one version, recorded as
  `[ed:edit at=<path> base=<document address> on=<node content address> [<op> …]]`.
  `on=` is what makes the edit rebase-able (§6.5).
- **§6.2 The operations and their command line** (closes vision §12 hole 3):

| Operation | Command line | Applies to |
|---|---|---|
| `set-attr` | `--set-attr <name>=<value>` | an element |
| `remove-attr` | `--remove-attr <name>` | an element |
| `replace` | `--replace <cx-text>` or `--replace-file F` | an element |
| `insert` | `--insert <cx-text> [--index i]` (default: append) | an element |
| `remove` | `--remove` | an element |
| `set-text` | `--set-text <text>` | an element with text content |
| `restore` | `--restore <version address>` | the document |

  Exactly one operation per `edit`; two refuse at usage (exit 2). An
  operation on a node of the wrong kind refuses `E_ED_OP`.
- **§6.3** An operation is applied to the canonical tree of the base version,
  and the result's address is computed from its strict canonical bytes.
- **§6.4 Before anything is written, the edit passes these checks in order**,
  and the first failure refuses and writes nothing: the file has not drifted
  (`E_ED_DRIFT`, file tier); the node at `--at` resolves; the operation
  applies to the node's kind (`E_ED_OP`); the result's text re-parses to the
  same canonical bytes (`E_ED_ROUNDTRIP`); the result validates against the
  declared schema at the `error` threshold (`E_ED_INVALID`, diagnostics as
  children).
- **§6.5 Node-level concurrency (vision ruling 11).** On `--commit`, if the
  head is no longer the edit's `base=` but the node's content address at the
  head equals the edit's `on=`, the edit is **rebased**: reapplied to the head,
  re-checked (§6.4), and committed, and the `ed:version` entry carries
  `rebased-from=<base>`. If the node's content address at the head differs
  from `on=`, the commit refuses `E_ED_NODE_CONFLICT`, and the refusal carries
  the head's version of the node as an `ed:node` child and the committing
  principal and time of the change, so the loser sees what won. Two people
  editing different nodes therefore never conflict; two editing the same node
  get a clean conflict on the second commit.
- **§6.6 Declared schema.** The document's own `[?cx schema-inline …]`, or the
  `.cxs` named by `open --schema` and recorded by address on the `ed:version`.
  Because `cx validate` requires `--schema=FILE.cxs`, the editor writes the
  inline schema to `<file>.ed/schema.cxs` on `open` and validates against
  that file; with neither, the proposal carries `[ed:validation schema=none]`,
  and `--require-schema` turns that into `E_ED_NO_SCHEMA`. (Closes vision
  §12 hole 5.)
- **§6.7 `ed:proposal`** (`edit` without `--commit`): writes nothing and
  carries `base=`, `on=`, `result=`, the `ed:edit`, an `ed:diff` (§3.9)
  between base and result, and the `ed:validation`. On the order of §3.7,
  `edit order.cx --at '/*[2]/*[1]' --set-attr qty=3`:

```cx
[ed:proposal surface=1 tier=file attested=false
  doc=sha2-256:79a1f636e2150adb1dc432f45f35dde1d0041bd7292b872128739837877ea661
  base=sha2-256:79a1f636e2150adb1dc432f45f35dde1d0041bd7292b872128739837877ea661
  on=sha2-256:2a63d766a79794b72128ad81e98136690800c1e1693dc45123725e96ee4e4880
  result=sha2-256:2c5b0416d6ddc6526304bc83c0fd5ff16649a7ad871f0899e30f0982177702d8
  [ed:edit at='/*[2]/*[1]'
    base=sha2-256:79a1f636e2150adb1dc432f45f35dde1d0041bd7292b872128739837877ea661
    on=sha2-256:2a63d766a79794b72128ad81e98136690800c1e1693dc45123725e96ee4e4880
    [set-attr name=qty value=3]]
  [ed:diff from=sha2-256:79a1f636e2150adb1dc432f45f35dde1d0041bd7292b872128739837877ea661
    to=sha2-256:2c5b0416d6ddc6526304bc83c0fd5ff16649a7ad871f0899e30f0982177702d8
    [ed:change kind=attribute-changed path='/*[2]/*[1]/@qty' before=2 after=3]]
  [ed:validation schema=none]]
```

  (Every address above is what `cx hash` prints for the documents named; the
  corpus case re-derives them by running the program.)
- **§6.8 Commit.** `edit … --base <base> --commit <result>` applies the same
  edit and refuses `E_ED_UNPREVIEWED` unless the recomputed result's address
  equals `<result>` or, after a rebase (§6.5), unless the rebased `ed:diff`
  equals the previewed one; in the rebase case the output carries the new
  address. A commit can only write a change whose diff was shown.
- **§6.9** A commit first writes the new file text through `cx fmt --data`,
  so comments and layout in untouched regions survive, and that text MUST
  canonicalize to the result's address (`E_ED_ROUNDTRIP` otherwise, nothing
  written). (Closes vision §12 hole 6.)
- **§6.10** Then, in order: the result is stored in `versions/` (file tier) or
  put (store tier), the `ed:version` is appended, and the file is replaced by
  atomic rename (file tier) or the alias advanced (store tier, §7.3).
- **§6.11** `open` reconciles an interrupted commit from the journal and the
  stored versions; a version is never lost.
- **§6.12** The editor never deletes a version or a comment.

## 7. The store tier and live collaboration

- **§7.1** At the store tier `<doc>` is a store URL or a name; the document is
  the store document behind an alias; versions are store puts; the journal is
  the alias's history; comments are puts keyed by `on=`; grants are store
  grants.
- **§7.2 Presence.** `open` registers the principal on the document's presence
  set with `role=` and `since=`; `show` and `edit` update `at=`; `close` or the
  session's end removes it. `presence` reads the set; the feed publishes
  `opened`, `moved`, `closed`.
- **§7.3 Alias advance is the commit.** The document's alias is a
  branch-class ref; the editor opens its store handle with
  `consistency=:linearizable-ref` (store.md §2, so an unguarded alias write
  refuses on this handle) and commits with the store's `branch` verb, whose
  fast-forward guard is the compare-and-set: from `base` (or the rebase head)
  to `result`. A losing advance refuses with the store's own
  `CXER1114 E_STORE_REF_CONFLICT` and its `[conflict … [ours … [diff …]]
  [theirs … [diff …]] [cas …]]` value; the editor runs §6.5 over `theirs`
  and either rebases or answers `E_ED_NODE_CONFLICT` with that value as
  `cause=`. The store's guard is the serialization point, so two commits
  never interleave.
- **§7.4 Conflict-free by construction**: comments, replies, proposals and
  presence are independent puts and never contend.
- **§7.5 Live changes.** Every commit, comment, grant and presence change is
  one `ed:event` on the feed. `watch` is `$live:observe` over the store's
  log (ref advances and document puts, live.md §2, §4), with a head-set
  cursor; a client that was away catches up with `$live:changes-since` from
  its last cursor, which `ed:event` carries as `cursor=`. The editor maps
  each ∂ frame to one `ed:event`: a ref advance of the document's alias is
  `committed`, a put under `comments/` is `commented`, a grant-table change is
  `granted` or `revoked`, a presence put is `opened`, `moved` or `closed`. The
  web page subscribes over SSE (the xap liveness contract) and re-renders the
  affected node, never the whole page. An agent's `watch` is the same
  subscription.
- **§7.6 Proposals from someone who may not commit.** A principal with
  `editor:comment` MAY run `edit` without `--commit`; the proposal is stored
  as a document under its result address, listed by `show` under
  `ed:proposals`, and committed by an `editor:edit` principal with
  `edit --accept <result>`, which runs §6.5 and §6.8 under the accepter's
  identity. The proposer never advances the alias (enforced by grant, not
  by the UI).
- **§7.7** The anonymous floor: a store MAY grant `editor:view` to the
  unauthenticated principal of a link; such a reader appears in presence as
  `principal=anonymous` and may do nothing else.

## 8. The stability contract

- **§8.1 Frozen in the basic tier:** the verb names of §3.2; the grammar of
  §3.1; the options `--at`, `--depth`, `--text`, `--body`, `--body-file`,
  `--reply-to`, `--orphans`, `--all`, `--base`, `--commit`, `--accept`,
  `--schema`, `--require-schema`, `--author`, `--surface`, `--doc` and the
  operation options of §6.2; the address forms of §3.5–§3.6; every output root
  of §3.2 and `ed:refusal`; the child names `ed:attr`, `ed:text`, `ed:child`,
  `ed:match`, `ed:change`, `ed:version`, `ed:here`, `ed:comment`, `ed:body`,
  `ed:edit`, `ed:diff`, `ed:validation`, `ed:proposals`, `ed:journal`,
  `ed:deprecated`; the comment shape of §5.1; the operations of §6.2; the
  sidecar layout of §4.1; the exit statuses of §3.4; the grant names of §2.1;
  the event kinds of §3.12; and the codes of §8.6.
- **§8.2** Any of these may grow: a verb, an option, an attribute, a child, an
  operation, a comment state, an event kind, a code in §8.6's range.
- **§8.3** Nothing frozen is removed, renamed, retyped or given a new meaning
  within one surface; a code is never reused.
- **§8.4** A client MUST ignore an attribute or child it does not know; the
  editor MUST ignore one it does not know in a stored comment or journal.
- **§8.5** Deprecation marks output with `[ed:deprecated name= use= since=]`
  and removal happens only in a new `surface=` value, with `--surface 1` kept
  for at least one cx release after the next surface ships.
- **§8.6 Codes.** The band `CXER7300–CXER7349` is registered to this feature
  in `governance.md` §9.6 (as the workbench; ruling R-1 renames the symbols
  there in the same commit). Same numbers, new prefix:

| Code | Name | Meaning |
|---|---|---|
| `CXER7300` | `E_ED_NOT_FOUND` | `<doc>` absent or unreadable |
| `CXER7301` | `E_ED_PARSE` | `<doc>` does not parse; `cause=` carries the reader's code |
| `CXER7302` | `E_ED_MULTIDOC` | more than one top-level document (§4.10) |
| `CXER7303` | `E_ED_AT_NO_MATCH` | `--at` names no node |
| `CXER7304` | `E_ED_AT_AMBIGUOUS` | a CXPath `--at` names more than one node |
| `CXER7305` | `E_ED_DRIFT` | the file changed outside the editor (§4.4) |
| `CXER7306` | `E_ED_STALE_BASE` | `--base` is neither the head nor rebase-able (§6.5) |
| `CXER7307` | `E_ED_UNPREVIEWED` | `--commit`'s address or diff is not the computed one (§6.8) |
| `CXER7308` | `E_ED_ROUNDTRIP` | the result does not round-trip (§6.4, §6.9) |
| `CXER7309` | `E_ED_INVALID` | the result fails its declared schema |
| `CXER7310` | `E_ED_NO_SCHEMA` | `--require-schema` and none declared |
| `CXER7311` | `E_ED_OP` | the operation does not apply to the node's kind |
| `CXER7312` | `E_ED_SIDECAR` | the sidecar is unreadable or fails replay (§4.6) |
| `CXER7313` | `E_ED_REPLY_TARGET` | `--reply-to` names no stored comment |
| `CXER7314` | `E_ED_DENIED` | the verb needs a grant the principal lacks (§2.3) |
| `CXER7315` | `E_ED_NODE_CONFLICT` | the node changed under the edit (§6.5) |
| `CXER7316` | `E_ED_PROPOSAL_GONE` | `--accept` names no stored proposal, or its node changed (§7.6) |
| `CXER7317` | `E_ED_NO_FEED` | `watch` or `presence` at a tier with no feed, when `--require-live` |

  `CXER7318–CXER7349` are reserved for growth.

## 9. The agent model

- **§9.1** An agent holds the same grants as a person (§2.4) and reads the
  same output documents; the MCP tool projection (RULED 1352) of §3.2's
  command defs is the agent's whole surface, with tool names `editor.show`,
  `editor.find`, `editor.comment`, `editor.edit`, `editor.diff`,
  `editor.history`, `editor.watch`, `editor.presence`.
- **§9.2** The modes are xap §21.1's dial: in turn-by-turn the agent proposes
  (§7.6) and a person accepts; in semi-auto the agent commits under
  `editor:edit` and a person can `restore`; in full-auto the agent commits and
  the person gets the journal and the feed.
- **§9.3 Propose-only is enforced**: an agent attenuated to `editor:comment`
  can run `edit` and store proposals, and cannot advance the alias; the
  person's `--accept` is the advance under the person's identity.
- **§9.4** The handoff brief (xap §21.1) for an editing agent is an
  `ed:proposals` listing: the ask (accept or refuse each), the diff, the
  validation, and the agent's note as a comment on the proposal.
- **§9.5** Budgets and revocation are the kernel's (`[bounds …]` meters, VC
  revocation); the editor shows remaining budget on `ed:presence` for an agent
  principal and converges on revocation at the agent's next verb.

## 10. Tiers, growth, and what is not here

- **§10.1 Basic (open)**, this document: one file or one store; the three roles
  at the file tier by OS user and at the store tier by store grant; comments,
  supersede-a-comment, proposals, presence, live changes, node-level
  conflicts; one tenant.
- **§10.2 Paid tiers** are separate packages that pin this one (vision §6):
  a **team** tier adds shared stores with seats and the anonymous floor
  managed per link; an **enterprise** tier adds attested identity through SSO,
  audit retention and legal hold on comments and versions, review across
  organizations (collaboration package), and design control for an adopter's
  product. None changes a frozen name.
- **§10.3 Growth without breaking**: `--doc <n>` lifts §4.10; `export` writes
  the review packet (the document followed by its comments as sibling
  documents in one file); view-by-shape (workbench#2) is a feature over
  `ed:node`; character-level merging inside a prose node (vision §9a) is a
  new operation `merge-text` and a new event kind.
- **§10.4 Not here:** keystroke co-editing across nodes; comment signing;
  garbage collection of the sidecar; a notebook (`notebook.md`); agent
  delegation and budgets (the kernel's).

## 11. Integration map

| cx component | What the editor takes from it | Normative where |
|---|---|---|
| cx-core-data | canonical form, `cx hash`, the data reader and writer | §3.6, §6.3 |
| cx-core-code | `cx select` (CXPath), `cx diff --format=json`, `cx validate`, `cx fmt --data`, the evaluator for the feature's own code | §1.2, §3.5, §3.9, §6.6, §6.9 |
| cx-platform-store | documents and puts; the branch-class alias and `branch`'s fast-forward guard (`CXER1114`, the `[conflict]` value); `consistency=:linearizable-ref`; grants; the log the feed reads | §7.1, §7.3 |
| cx-platform-live | `$live:observe` and `$live:changes-since` with head-set cursors, the ∂ frames `watch` maps to events | §7.5 |
| cx-platform-xap | the kernel: principals, grants (PEP), the dial, delegation, the command-def projection | §2, §9 |
| cx-platform-ux | the web rendering of every `ed:` document; the SSE page subscription | §3.4, §7.5 |
| cx-platform-agent | the MCP tool projection of §3.2 | §9.1 |
| cx-platform-audit | every store-tier act is an audit row by the store's own rule | §7 |
| cx-platform-identity | DID principals, sessions, the anonymous floor | §2.2, §7.7 |
| the shell | hosts the feature; the editor never imports it | §1.1 |

## 12. Conformance

- **§12.1** The corpus is `conformance/editor.cxd`, graded by `cx corpus` under
  `make check`; an empty corpus fails the gate. The smoke case of
  `conformance/workbench.cxd` moves here with the `ed:` prefix.
- **§12.2 Case families, written before the implementation**, one per row:

| Family | What it proves |
|---|---|
| addresses | `cx hash` of §3.7's order and line equal the addresses above; a node path round-trips through `cx select` |
| show, find, history, diff | each root carries exactly the frozen attributes and children; `ed:diff` of §3.9 |
| comment | §5.1 shape; a comment leaves the document's address unchanged; carried and orphaned states; a reply is not an orphan |
| edit | each operation of §6.2 on its node kind; the wrong kind refuses `E_ED_OP`; the proposal of §6.7 |
| commit | a commit without its preview refuses; a commit writes through `cx fmt --data` and keeps an untouched comment in the source; every refusal leaves the file's bytes unchanged |
| replay | the journal alone reproduces every address |
| concurrency | two edits on different nodes both commit (the second rebased); two on one node: the second refuses `E_ED_NODE_CONFLICT` with the winner's node |
| grants | each role's allowed and refused verbs; `E_ED_DENIED` names the grant |
| proposals | a commenter's proposal is stored; an editor accepts it; the alias advances under the accepter |
| live | `watch` yields one event per commit, comment and presence change, in order |
| stand-alone | the feature boots under a bare xap host with no shell (vision ruling 8) |

## 13. Completeness checklist

| Capability | Section | Case family |
|---|---|---|
| view a document by meaning, at any depth | §3.7 | show |
| find by path, CXPath or text | §3.8 | find |
| comment, reply, supersede, carry across versions | §5 | comment |
| safe edit: preview, validate, commit only what was shown | §6 | edit, commit |
| history, diff, restore | §3.9, §3.10, §6.2 | diff, replay |
| three roles by grant | §2 | grants |
| presence and live changes | §7.2, §7.5 | live |
| node-level concurrency | §6.5, §7.3 | concurrency |
| agent proposes, person accepts | §7.6, §9 | proposals |
| works without the shell | §1.1 | stand-alone |
| file tier to store tier with no format cliff | §1.5 | addresses, replay |

## 14. Rulings (taken by the owner 2026-10-24, all as recommended; cx-decisions `ledger/rulings_2026_10_24_shell.md`)

- **R-1** Owner's ruling, 2026-10-24: (a), EDITOR-1a. Rename the registered symbols `E_WB_*` to `E_ED_*` on the
  `CXER7300–7349` row of governance §9.6 and add 7314–7317. (a) Yes, same
  commit as this spec's approval. **Recommended.** (b) Keep `E_WB_*`.
- **R-2** Owner's ruling, 2026-10-24: (a), EDITOR-2a. Rebase on commit (§6.5): (a) rebase when the node is unchanged and
  report the new address. **Recommended.** (b) Always refuse a moved head;
  the client re-previews. Simpler, and two people editing different nodes
  then fight over the head.
- **R-3** Owner's ruling, 2026-10-24: (a), EDITOR-3a. Inline schema (§6.6): (a) the editor writes it to a sidecar file for
  `cx validate`. **Recommended now.** (b) File a core gap so `cx validate`
  reads `[?cx schema-inline …]` itself, and wait.
- **R-4** Owner's ruling, 2026-10-24: (a), EDITOR-4a. The anonymous floor (§7.7) in the basic tier: (a) yes, view only.
  **Recommended.** (b) Team tier only.
