# Contributing to &lt;REPO&gt;

This file is a pointer. The rules it points at are not restated here, because a
second copy of a rule is a rule that drifts.

## Before writing any CX

```
cx primer
```

That prints the primer embedded in the `cx` you are running, so it always
matches your toolchain. CX post-dates every language model's training data;
whatever you recall about a language called "CX" is not this one.

## The rules that do not bend

`AGENTS.md` in `cx` — the spec is the only truth, the conformance corpus is the
executable truth, no stubs, tooling is written in CX, work lands on the current
release branch, follow-ups go in the issue tracker with a kind, an `area:*` and
a `prio:*` label. They apply here unchanged.

## Building and testing

```
make deps        # the pins, at their shas, into deps/
make deps-check  # they are where deps.cxd says — no network
make lint
make corpus      # refuses until a released cx can grade a .cxd — see the Makefile
make check
```

`make check` is what `.github/workflows/gate.yml` runs on the runner whose
label this repository's role names. It grades **this repository only, against
pinned releases**.

`main` moves only on a read that includes `make corpus` and `make corpus-lane-off`
(or `cx corpus` of every conformance file in the default environment, and of
`journal.cxd` and `audit.cxd` with `CX_JRN_RUN=0`) on a cx built from the candidate sha.
A cancelled or queued gate run is no read
(https://github.com/cx-home/cx-platform-store/issues/176: nine corpus reds reached `main`
with the journal lane default while every gate run on `main` was cancelled). The union across every repository runs in `cx` when a pin
advances, and it is on nobody's path (#1589, the integration model).

## Moving a pin

Do not edit `deps.cxd` by hand to chase a release. `.github/workflows/
bump-pins.yml` opens the pull request when a repository below releases; review
that. A hand edit is for a deliberate pin — a fix you need before its release —
and it carries the reason in the commit message.

The format is `spec/03-approved/process/repository-dependency-pins.md` in `cx`
(RULED: RS-7). `sha` is the pin; `tag` is the name it was taken from.

## Decisions

A decision that governs more than this repository lives in `cx-decisions` and
is cited `RULED: <id>` in the commit subject that acts on it. A decision about
this repository alone lives here. **The decision comes before the work**, not
after it.

## Issues

Here, for this repository. Every one carries a kind label, an `area:*` label
and a `prio:*` label — `LABELS.md` has the set and the `gh label create` loop.
Release epics live in `cx`.
