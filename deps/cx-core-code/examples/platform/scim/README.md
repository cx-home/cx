# SCIM 2.0 — the provisioning half of enterprise SSO

Two runnable scenarios. Each is a directory with a `run.sh` and an
`expected.txt`; the grader runs the driver from inside its directory and
compares its whole output, exit codes included.

```sh
cd examples/platform/scim/projection && CX=cx sh run.sh
```

| Scenario | What it shows |
| -------- | ------------- |
| [`provisioning/`](provisioning/) | A round trip as a service provider sees it: validate the resource, parse and match a filter, apply the identity provider's `PatchOp` |
| [`projection/`](projection/) | What a response is allowed to carry — and the credential leak that projection closes |

## Every verb is pure, and that is the load-bearing fact

`cx-stdlib/scim` does no I/O, reads no clock, and needs no capability. It is
the **semantics** half, not a mounted service: filters, patch application,
validation, projection and the wire envelopes. The only `--allow-read` in
these scenarios is for reading the two request payloads off disk in
`provisioning/`, and the projection scenario needs no grant at all.

That is why the subtle part is testable. `apply-patch` is where a
provisioning integration actually goes wrong, and it is a pure function of
(resource, patch, schemas) — so every corner is reachable from a literal.

## Three corners the provisioning transcript pins

- **The `PatchOp` body arrives WHOLE.** A service provider unwraps nothing.
  The operations key is spelled `Operations` in the RFC and `operations` by
  real deployments, and both are accepted — as is `Replace` with a capital
  R, which a major identity provider sends.
- **`add` means append or replace depending on the target's ARITY.** Same
  verb, different meaning for a multi-valued and a single-valued attribute,
  which is why schema knowledge is not optional. Adding a member with
  `primary: true` clears `primary` on its siblings; watch the first email in
  the transcript go `primary: false`.
- **`validate` returns the validated RESOURCE, never a boolean beside a
  resource the caller might then use unvalidated.** A
  boolean-and-a-document API is how the unchecked document gets used.

## Projection: `returned` outranks the request, in both directions

Core `password` is `mutability: writeOnly, returned: never`. After a patch
that sets it, the resource map **holds** it — the patch set it. Echoing that
map back is the leak. `[$scim:project $r {}]`, with no narrowing options at
all, is the fix: the default set is `returned: default`, and `never` is not
in it.

- `never` survives an explicit `attributes=password`. Asking by name does
  not get it.
- `always` survives an `excludedAttributes` naming it. `id` and `schemas`
  come back regardless.
- **A page projects every member.** `list-response` applies projection to
  each `Resources` entry with no options passed — a page must no more carry
  `password` than a single resource, and a page is the surface a deployment
  forgets.
- `attributes` and `excludedAttributes` together is a refusal
  (`cx-err:CXER5600`), not a guess about which was meant.

`projection/no-leak.cx` turns that from something you can see into something
that is checked: it searches the emitted bytes of all five projected
surfaces for the attribute name, and it **proves the check is live first**
by asserting that the unprojected echo fails it. Five `[clean …]` rows
beside a check that catches nothing would be worth nothing.
