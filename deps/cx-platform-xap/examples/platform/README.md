# Platform and enterprise component examples

Runnable examples of each enterprise/platform component, and of them working
together. Every example here is **graded in the build** — `make
verify-examples` runs each scenario and compares its whole output against
the recorded transcript, exit codes included. An example that stops working
reds a lane; an example that nothing runs is not an example.

| Component | Scenarios | What it covers |
| --------- | --------- | -------------- |
| `sso/` — **extracted** | — | The three SSO scenarios, the mock identity provider and the deployment moved to [cx-platform-sso](https://github.com/cx-home/cx-platform-sso) with the module (RULED: RS-12). `cx` reaches them as the checkout `deps.cxd` pins: `make deps-sync`, then `deps/cx-platform-sso/examples/platform/sso/`. `make test-sso-interop-lane` still runs the networked half from there against this tree's binary |
| [`scim/`](scim/) | 2 | Filters, `PatchOp` application, and attribute projection — what a response is allowed to carry |
| `flow/` — **extracted** | — | The checkout and simulate scenarios moved to [cx-platform-flow](https://github.com/cx-home/cx-platform-flow) with the module (RULED: RS-12). `cx` reaches them as the checkout `deps.cxd` pins: `make deps-sync`, then `deps/cx-platform-flow/examples/platform/flow/`. The `cx flow` verbs they drive stay in this repository (RULED: RS-20), and `make test-flow-umbrella` grades them from there against this tree's binary |
| [`xap/`](xap/) | 1 | A whole XAP instance as `cx xap init` writes it, passing the compose gate and the surface check with nothing fixed up |
| [`together/`](together/) | 1 | An SSO login's principal becomes a flow run's actor, under the XAP layer that governs the same domain — and since the extractions the login half is imported from the pinned `deps/cx-platform-sso/` checkout and the flow document and its acts from `deps/cx-platform-flow/`, so the scenario needs `make deps-sync` first |

## How a scenario is shaped

One scenario is one **directory** holding:

- `run.sh` — the driver. It runs from inside its own directory with `$CX`
  bound to the `cx` binary being graded, so every path it writes is
  relative and its output carries no absolute path. It echoes each
  command's exit code into its own output.
- `expected.txt` — the whole transcript, byte for byte.
- the documents and programs the driver runs.

```sh
cd examples/platform/<component>/<scenario> && CX=cx sh run.sh
```

`tools/verify-examples.sh` grades them, and it enforces two structural
rules besides comparing output:

- **Every `.cx` file under `examples/platform/` is reached by a scenario.**
  A file no driver runs and no scenario names is a FAIL, not a skip.
- **A directory with a `run.sh` and no `expected.txt` is a FAIL**, and so is
  the reverse. A scenario that asserts nothing is worse than no scenario.

## Two things the transcripts pin on purpose

**Exit codes are asserted, so refusals count as answers.** Several scenarios
end on a deliberate failure — a missing capability grant, a token that
should not be accepted, an argument that fails a declaration. Those lines
are the valuable ones, and a driver that swallowed their status would turn
them into decoration. Each `run.sh` captures `$?` into a variable BEFORE
echoing anything else, because the newline-supplying `echo` would otherwise
be the command whose status is reported.

**Nothing here reads a clock or a random source.** Where a time is needed it
is passed as an argument; where an actor would default to the OS user it is
named explicitly. That is what lets a transcript be an assertion instead of
a snapshot — and it is why `--actor=` appears on every `cx flow run` line
even though it has a default.

## What these examples do not do

They bind no ports, mount no services, and reach no network. That is a
property of the surfaces they exercise rather than a limitation chosen for
convenience: the SCIM module is pure, the deciding half of OpenID Connect
is pure, `--ephemeral` is an in-process journal, and XAP composition is a
read. Each component's README says exactly which legs of its protocol are
therefore NOT exercised, rather than leaving a reader to infer it from a
green check.
