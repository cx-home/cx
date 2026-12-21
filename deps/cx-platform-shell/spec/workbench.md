# cx workbench — open, browse, comment on and safely modify a CX document

**Status:** MVP design, v0.18 — not yet implemented. The owner moved this work
out of `cx-private#750` into this repository on 2026-10-06; #750's body is the
design input and its sibling-shape sketch is the precedent §5 follows.

**Convention:** every claim is a numbered sentence, cited `§n.m`. MUST, MUST
NOT and MAY are normative. §7 says which sentences are frozen.

---

## 1. Scope

- **§1.1** The workbench is one subcommand, `cx workbench`, that opens a CX
  document, browses it, comments on any node of it and modifies it safely.
- **§1.2** It is a consumer of verbs cx already ships, not a new system feature:
  identity is `cx canonical` and `cx hash`, selection is CXPath (`cx select`),
  comparison is `cx diff`, validation is `cx validate`, and writing the file is
  the lossless formatter (`cx fmt`). It adds no language construct and no store
  machinery.
- **§1.3** Every verb's output is a CX document (§3.3), so a client composes on
  documents, not on text. The web renderer that cx-platform-ux will provide
  renders those same documents and invokes those same verbs; it adds no verb
  and holds no state of its own.
- **§1.4** The MVP's target is the file tier: one document in one file on a
  local disk, with the workbench's own records in a sidecar directory beside it
  (§4.1). The store tier is growth (§8.1).
- **§1.5** The reader the workbench is for is the person who is not a developer
  (a reviewer, an approver, a domain expert) and the agent acting for one; both
  read the same output documents.

## 2. Addresses

- **§2.1** A document's address is `sha2-256:` followed by the lowercase hex
  SHA-256 of its strict canonical bytes — exactly the value `cx hash` prints. It
  is the document's only id.
- **§2.2** A version is a document address. Two files whose canonical bytes are
  equal are one version, whatever their layout, comments or file names.
- **§2.3** A node path is positional: `/` names the root element; `/i` names the
  root's i-th element child, counting from 1 over element children only; steps
  repeat (`/2/1`); a final `@name` names an attribute of the element the path
  reaches (`/2/1@status`).
- **§2.4** A node address is a document address followed immediately by a node
  path (`sha2-256:9f…/2/1`); it names one node of one version, exactly.
- **§2.5** A node's content address is the address (§2.1) of the element the
  path reaches, taken as a standalone document; for an attribute path it is the
  content address of the owning element.
- **§2.6** `--at` accepts a node path, a node address or a CXPath expression; a
  CXPath MUST match exactly one node, and the workbench refuses otherwise
  (§7.6, `E_WB_AT_NO_MATCH`, `E_WB_AT_AMBIGUOUS`).
- **§2.7** Output always carries the resolved positional path, never the CXPath
  the caller typed, so a client never has to evaluate a query to know where it
  is.
- **§2.8** A node path is valid only against the version it was resolved in;
  what carries a node across versions is its content address (§5.4).

## 3. Command grammar

- **§3.1** The grammar is `cx workbench <verb> <doc> [--at <address>]
  [<verb options>]`, where `<doc>` is a file path in the MVP.
- **§3.2** There are seven verbs:

| Verb | Writes | Output root | What it does |
|---|---|---|---|
| `open` | sidecar | `wb:session` | adopts the file: creates the sidecar if absent, records the current version, reports address, schema, element count and comment count; idempotent |
| `show` | nothing | `wb:node` | the node at `--at` (default `/`): its head, attributes, text, its element children as `wb:child` stubs to `--depth n` (default 1), and the comments on it |
| `find` | nothing | `wb:matches` | `find <doc> <cxpath>` or `find <doc> --text <s>`: every match as `wb:match` with its path and content address, in document order |
| `comment` | sidecar | `wb:comments` | with `--body <text>` (or `--body-file F`) adds a comment on the node at `--at`; without, lists the comments on it; `--reply-to <comment address>` threads |
| `edit` | the file and sidecar, only with `--commit` | `wb:proposal` | one operation (§6.2) at `--at`; previews by default (§6.6) |
| `diff` | nothing | `wb:diff` | between two versions, `diff <doc> [<from>] [<to>]` (default: the head's parent and the head) |
| `history` | nothing | `wb:history` | the journal (§4.5) as `wb:version` entries, newest last |

- **§3.3** Standard output is exactly one CX document whose root head is the one
  §3.2 names for the verb, or `wb:refusal` when the verb refuses; nothing else
  is ever written to standard output.
- **§3.4** Every output root carries `surface=1` (§7.5) and `doc=` the address
  of the version the verb ran against.
- **§3.5** The exit status is cx's convention: 0 the verb did what it was asked,
  1 a refusal (the `wb:refusal` document is on standard output), 2 a usage
  error.
- **§3.6** A `wb:refusal` carries `code=` (a `cx-err:CXERnnnn` code from §7.6),
  `name=` (its `E_WB_*` symbol) and `message=`, and MAY carry a `cause=` with the
  underlying reader's or validator's own code, which is passed through and never
  re-coded.
- **§3.7** Diagnostics for a human MAY go to standard error; no client may parse
  them, and no information a client needs appears only there.

## 4. The document model

- **§4.1** The sidecar of `<file>` is the directory `<file>.wb/` beside it,
  holding `versions/<hex>.cx` (the canonical text of every version the workbench
  has seen, named by its address), `comments/<hex>.cx` (every comment, named by
  its own address) and `journal.cx` (§4.5).
- **§4.2** The file is the working copy of the head; the head is the version the
  journal's last `wb:version` entry names.
- **§4.3** The workbench writes the document file only on a committed edit
  (§6.7); `open`, `show`, `find`, `comment`, `diff` and `history` never write it.
- **§4.4** When the file's address differs from the head, the file has drifted:
  read verbs run against the file as it is and carry `drift=true` on their root;
  `edit --commit` refuses with `E_WB_DRIFT`; `open` adopts the file as a new
  version with `origin=external`.
- **§4.5** The journal is one CX document, `[wb:journal surface=1 …]`, whose
  children are `wb:version` entries appended in order and never rewritten; each
  carries `doc=`, `parent=` (absent on the first), `origin=` (`open`, `edit`,
  `external`), `author=` and `time=`, and an `origin=edit` entry carries the
  `wb:edit` it applied (§6.1).
- **§4.6** Replay is the session's correctness property: applying each
  `origin=edit` entry's `wb:edit` to its `parent=` version MUST yield exactly
  that entry's `doc=`, so the journal alone reproduces every version's address.
- **§4.7** A workbench session is the journal; there is no other session state,
  and deleting the sidecar loses history and comments but never the document.
- **§4.8** The author is `--author`, else `CX_WORKBENCH_AUTHOR`, else the
  operating-system user; at the file tier it is a claim and not an attestation,
  and every root says so with `attested=false`.
- **§4.9** The file tier offers no concurrency control beyond §6.4's check that
  the base is the head; the output states that limit rather than hiding it.
- **§4.10** A file holding more than one top-level document is refused in the
  MVP with `E_WB_MULTIDOC`.

## 5. Comments

- **§5.1** A comment is a CX document of its own, root `wb:comment`, with the
  attributes `surface`, `on`, `doc`, `path`, `author` and `time`, an optional
  `reply-to`, and exactly one `wb:body` child holding the comment's text. On the
  document `[order id=o-1041 [customer 'Ada Lovelace'] [lines [line sku=A-7
  qty=2 ship=2026-10-20]]]`, a comment on its one `line` (path `/2/1`; both
  addresses are what `cx hash` prints for the document and for that element) is:

```cx
[wb:comment surface=1
  on=sha2-256:2a63d766a79794b72128ad81e98136690800c1e1693dc45123725e96ee4e4880
  doc=sha2-256:79a1f636e2150adb1dc432f45f35dde1d0041bd7292b872128739837877ea661
  path=/2/1 author=ada time=2026-10-06T23:59:00Z
  [wb:body 'The ship date contradicts the contract annex.']]
```

- **§5.2** `on=` is the content address (§2.5) of the node commented on and is
  the comment's key; `doc=` and `path=` record the version and the position
  where it was made.
- **§5.3** A comment is stored as `comments/<hex>.cx` under its own address and
  is never rewritten; editing or retracting a comment is not in the MVP (§9).
- **§5.4** A comment applies to every node, in any version, whose content
  address equals its `on=`; `show` marks it `state=current` when its `doc=` is
  the shown version and `state=carried` when it reached the node by content
  equality from another version.
- **§5.5** `comment --orphans` lists the comments whose `on=` no node in the head
  has, as `state=orphaned`; a comment is never silently dropped.
- **§5.6** A comment never enters the document: adding, listing or orphaning
  comments leaves the document's bytes and its address unchanged.
- **§5.7** A reply is a comment whose `reply-to=` names another comment's
  address and whose `on=` is that comment's address, so a thread is comments on
  comments and needs no further shape.
- **§5.8** If cx rules a product-independent comment shape (#750's
  `[comment on=…]`), the workbench reads it as a `wb:comment` and keeps writing
  `wb:comment` until §7.5 retires the old shape; the change never breaks a
  stored comment.

## 6. Safe modification

- **§6.1** An edit is one operation at one node of one version, recorded as
  `[wb:edit at=<path> base=<document address> [<op> …]]`.
- **§6.2** The operations are `set-attr name= value=`, `remove-attr name=`,
  `replace` (the new subtree, as CX text), `insert index=` (a new element child,
  as CX text), `remove`, and `restore version=` (the whole document becomes an
  earlier version from `versions/`).
- **§6.3** An operation is applied to the canonical tree of the base version,
  and the result's address is computed from its strict canonical bytes (§2.1).
- **§6.4** Before anything is written, the edit passes five checks in order, and
  the first failure refuses and writes nothing: the file has not drifted
  (`E_WB_DRIFT`) and, when `--base <address>` is given, it is the head
  (`E_WB_STALE_BASE`); `--at` resolves
  (§2.6); the operation applies to that node's kind (`E_WB_OP`); the result's
  text re-parses to the same canonical bytes (`E_WB_ROUNDTRIP`); and the result
  validates against the document's declared schema at the `error` threshold
  (`E_WB_INVALID`, with the validator's diagnostics as children).
- **§6.5** The declared schema is the document's own `[?cx schema-inline …]`, or
  the `.cxs` named by `open --schema` and recorded by address on the
  `wb:version` entry; with neither, the proposal carries
  `[wb:validation schema=none]`, and `--require-schema` turns that into
  `E_WB_NO_SCHEMA`.
- **§6.6** `edit` without `--commit` writes nothing and prints a `wb:proposal`
  carrying `base=`, `result=` (the result's address), the `wb:edit`, a `wb:diff`
  between base and result, and the `wb:validation`.
- **§6.7** `edit … --base <base address> --commit <result address>` applies the
  same edit, and refuses with `E_WB_UNPREVIEWED` unless the result's address
  equals the one given, so a commit can only write a result whose diff was
  shown; the proposal prints both addresses for the client to pass back.
- **§6.8** A commit first writes the new file text through the lossless
  formatter, so comments and layout in untouched regions of the source
  survive, and that text MUST canonicalize to the result's address; when it
  does not, the commit refuses with `E_WB_ROUNDTRIP` and nothing is written.
- **§6.9** Then, in this order, the commit stores the result in `versions/`,
  appends its `wb:version` entry to the journal, and replaces the file by an
  atomic rename.
- **§6.10** `open` reconciles an interrupted commit from the journal and
  `versions/`: a version is never lost, and the file is left at the journal's
  head.
- **§6.11** The workbench never deletes anything in the sidecar; every version
  it has seen stays in `versions/`.

## 7. The stability contract

- **§7.1** Frozen in the MVP: the seven verb names; the grammar of §3.1; the
  options `--at`, `--depth`, `--text`, `--body`, `--body-file`, `--reply-to`,
  `--orphans`, `--base`, `--commit`, `--schema`, `--require-schema`, `--author`,
  `--surface`; the
  address forms of §2; the output root names of §3.2 and `wb:refusal`; the child
  names `wb:child`, `wb:attr`, `wb:match`, `wb:body`, `wb:edit`, `wb:diff`,
  `wb:validation`, `wb:version`, `wb:journal`, `wb:deprecated`; the comment shape of §5.1; the
  operation names of §6.2; the sidecar layout of §4.1; the exit statuses of
  §3.5; and the codes of §7.6.
- **§7.2** Any of these may grow: a new verb, a new option, a new attribute, a
  new child element, a new operation, a new comment state and a new code inside
  §7.6's range.
- **§7.3** Nothing frozen is ever removed, renamed, retyped or given a new
  meaning within one surface; a code is never reused.
- **§7.4** A client MUST ignore an attribute or child element it does not know,
  and the workbench MUST ignore one it does not know in a stored comment or
  journal; this rule is what makes §7.2's growth non-breaking.
- **§7.5** Deprecation: a frozen name may be deprecated but keeps working for the
  life of its surface; output that uses a deprecated name carries a
  `[wb:deprecated name= use= since=]` child; removal happens only in a new
  surface, which is a new value of the root's `surface=` attribute, and
  `--surface 1` keeps producing surface-1 output for at least one cx release
  after the new surface ships.
- **§7.6** The workbench claims `CXER7300–CXER7349`, symbol prefix `E_WB_*`, to
  be registered in `spec/03-approved/process/governance.md` §9.6 in `cx` before
  the first emission, under that registry's own rule:

| Code | Name | Meaning |
|---|---|---|
| `CXER7300` | `E_WB_NOT_FOUND` | `<doc>` is absent or unreadable |
| `CXER7301` | `E_WB_PARSE` | `<doc>` does not parse; `cause=` carries the reader's code |
| `CXER7302` | `E_WB_MULTIDOC` | more than one top-level document (§4.10) |
| `CXER7303` | `E_WB_AT_NO_MATCH` | `--at` names no node |
| `CXER7304` | `E_WB_AT_AMBIGUOUS` | a CXPath `--at` names more than one node |
| `CXER7305` | `E_WB_DRIFT` | the file changed outside the workbench (§4.4) |
| `CXER7306` | `E_WB_STALE_BASE` | the edit's base is not the head |
| `CXER7307` | `E_WB_UNPREVIEWED` | `--commit`'s address is not the computed result (§6.7) |
| `CXER7308` | `E_WB_ROUNDTRIP` | the result does not round-trip to its own address (§6.4, §6.8) |
| `CXER7309` | `E_WB_INVALID` | the result fails its declared schema |
| `CXER7310` | `E_WB_NO_SCHEMA` | `--require-schema` and no schema is declared |
| `CXER7311` | `E_WB_OP` | the operation does not apply to the node's kind |
| `CXER7312` | `E_WB_SIDECAR` | the sidecar is unreadable or its journal fails replay (§4.6) |
| `CXER7313` | `E_WB_REPLY_TARGET` | `--reply-to` names no stored comment |

- **§7.7** `CXER7314–CXER7349` are reserved for the workbench's growth.

## 8. How it grows without breaking

- **§8.1** The store tier makes `<doc>` accept a store URL (`cx-store://…` or a
  local store directory): comments become store puts, the journal becomes the
  store's history, and every output document keeps its §3.2 shape.
- **§8.2** The web renderer is cx-platform-ux rendering the §3.2 documents and
  invoking the §3.2 verbs; the day a workbench module imports it, it becomes a
  `deps.cxd` row.
- **§8.3** A multi-document file becomes addressable with a `--doc <n>` option,
  lifting §4.10 without changing any existing output.
- **§8.4** A review packet — the document followed by its comments as sibling
  documents in one file, #750's mailable form — becomes an `export` verb.
- **§8.5** A proposal from someone who may not commit becomes a stored
  `wb:proposal` that another author commits by its result address, which §6.7
  already makes well-defined.

## 9. Not in the MVP

- **§9.1** A web UI (the renderer is cx-platform-ux's, §8.2).
- **§9.2** Multiple users with attributed, attested identity (§4.8); the store
  tier (§8.1).
- **§9.3** Live collaboration: no change feed and no keystroke-granular
  co-editing; concurrent edits are refused by §6.4, not merged.
- **§9.4** Formats other than CX; a JSON, YAML or XML file is converted with
  `cx --from=…` first, and the workbench sees only the CX result.
- **§9.5** Editing, retracting or signing a comment; garbage collection of the
  sidecar; a notebook or eval session (cx-private#731); agent delegation and
  budgets.

## 10. Conformance

- **§10.1** The corpus is `conformance/*.cxd`, graded by `cx corpus` under
  `make check`; an empty corpus fails the gate.
- **§10.2** The MVP corpus holds one smoke case: the §5.1 comment parses and
  carries exactly §5.1's attribute names and one `wb:body`.
- **§10.3** The implementation lands with, at least, one case per verb and one
  per property: replay reproduces every address (§4.6); a comment leaves the
  document's address unchanged (§5.6); a commit without its preview refuses
  (§6.7); every refusal leaves the file's bytes unchanged (§6.4); and a carried
  comment follows an unchanged node across an edit elsewhere (§5.4).
