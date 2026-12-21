# cx-platform-connector — the label set

`AGENTS.md` rule 9: a follow-up belongs in the issue tracker **with a kind
label, an `area:*` label and a `prio:*` label** — not in a code comment and not
in a scratch file. This is that set, per repository.

Inherited from `cx-private` at their exact names and colours, so an issue that
moves between repositories keeps its labels.

## Kind

| Label | Colour | Description |
|---|---|---|
| `bug` | `d73a4a` | Defect |
| `enhancement` | `a2eeef` | New feature or request |
| `documentation` | `0075ca` | Improvements or additions to documentation |
| `design` | `fbca04` | Design/direction needed before impl |
| `perf` | `c5def5` | Performance/efficiency work |
| `question` | `d876e3` | Further information is requested |
| `cx-gap` | `5319e7` | A task CX could not do, filed BEFORE another language ran (RULED: CXF-1) |
| `duplicate` | `cfd3d7` | This issue or pull request already exists |
| `wontfix` | `ffffff` | This will not be worked on |
| `archived` | `cfd3d7` | Ruled out of the current release and kept for the record (cite the decision) |

## Area

In a component repository the **repository is the area**, so `area:*` narrows
*within* it rather than naming the product. Pick the axes this repository
actually has; three or four is plenty, and an area nobody uses is worse than
none.

| Label | Colour | Description |
|---|---|---|
| `area:module` | `0e8a16` | The module's own surface — its verbs, its semantics |
| `area:spec` | `1d76db` | The normative text |
| `area:corpus` | `c2e0c6` | The conformance corpus |
| `area:gate` | `bfd4f2` | The gate, the workflows, the pins |

## Priority

| Label | Colour | Description |
|---|---|---|
| `prio:high` | `d73a4a` | Crash/soundness/release-blocking — fix next |
| `prio:medium` | `fbca04` | Real cost or pending decision — schedule deliberately |
| `prio:low` | `0e8a16` | Backlog/placeholder — fine to defer |

## Repository-specific

| Label | Colour | Description |
|---|---|---|
| `pin-bump` | `0075ca` | A pull request from `bump-pins.yml`; red ones stay open (RULED: RS-7) |

**No release label.** Release epics live in `cx` (RULED: RS-11); a `v0.x` label
here would be a second place to look.

## Creating them

```sh
while IFS='|' read -r name colour desc; do
  [ -n "$name" ] || continue
  gh label create "$name" --color "$colour" --description "$desc" --force
done <<'LABELS'
bug|d73a4a|Defect
enhancement|a2eeef|New feature or request
documentation|0075ca|Improvements or additions to documentation
design|fbca04|Design/direction needed before impl
perf|c5def5|Performance/efficiency work
question|d876e3|Further information is requested
cx-gap|5319e7|A task CX could not do, filed BEFORE another language ran (RULED: CXF-1)
duplicate|cfd3d7|This issue or pull request already exists
wontfix|ffffff|This will not be worked on
archived|cfd3d7|Ruled out of the current release and kept for the record
area:module|0e8a16|The module's own surface
area:spec|1d76db|The normative text
area:corpus|c2e0c6|The conformance corpus
area:gate|bfd4f2|The gate, the workflows, the pins
prio:high|d73a4a|Crash/soundness/release-blocking — fix next
prio:medium|fbca04|Real cost or pending decision — schedule deliberately
prio:low|0e8a16|Backlog/placeholder — fine to defer
pin-bump|0075ca|A pull request from bump-pins.yml; red ones stay open (RULED: RS-7)
LABELS
```
