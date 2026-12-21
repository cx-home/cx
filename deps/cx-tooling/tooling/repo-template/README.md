# The component repository template (RULED: RS-7, RS-12)

RS-12: *"The repository template (gate, release lane, bump-PR job, `cx deps sync`) exists
BEFORE the first extraction, or the repository count is the new choke point."* This directory is
that template. It is the skeleton every repository of the multi-repo shape starts from — the
files that are the same in all twenty-three live repositories, with the per-repository parts
marked `<REPO>`, `<ROLE>` and `<MODULE>`.

Nothing here is wired into this repository's build. It is copied.

## What is in it

| File | What the new repository gets |
|---|---|
| `README.template.md` | the front page: what the repository is, its pin statement, its front-door pointer, the break policy |
| `Makefile` | `help`, `deps`, `deps-check`, `lint`, `corpus`, `build`, `check` — the component gate, reading `deps/` through V's `-path` for a V repository |
| `deps.cxd` | the pin document, empty, with the format's pointer |
| `.gitignore` | `deps/` and the rest |
| `CONTRIBUTING.md` | the pointer: how to build, how a pin bumps, where the decisions live |
| `LABELS.md` | the label set (`kind`, `area:*`, `prio:*`) and the `gh label create` loop |
| `HISTORY-FILTER.md` | the `git filter-repo` recipe that creates the repository from this one's history |
| `.github/workflows/gate.yml` | the component gate on every push and pull request |
| `.github/workflows/release.yml` | tag → release |
| `.github/workflows/bump-pins.yml` | a lower repository released → a PR here bumping `deps.cxd` |

## Creating a repository from it

1. `HISTORY-FILTER.md` — filter this repository's history down to the new repository's paths.
2. Copy every file here into it, renaming `README.template.md` to `README.md`, and replace
   `<REPO>`, `<ROLE>`, `<MODULE>` and `<WHAT IT IS>` throughout.
3. Copy `scripts/deps_pins.cx` and `scripts/deps_sync.cx` from `cx` into the new repository's
   `tooling/`. **This is a bootstrap copy and it is the one copy in the repository**: a pinned
   dependency cannot deliver the program that fetches pinned dependencies. `bump-pins.yml`
   refreshes it with the pins, and the letter in
   `_gate_evidence/pipeline_template/RESULTS.md` records what removes it.
4. Fill `deps.cxd` with one row per pinned repository (the format is
   [`cx-private:spec/03-approved/process/repository-dependency-pins.md`](https://github.com/cx-home/cx-private/blob/main/spec/03-approved/process/repository-dependency-pins.md)).
5. `LABELS.md` — create the labels.
6. Register the repository's runner role (below) on a box, and push.

## The runner label scheme

#1591's runner item: *"self-hosted GitHub runners per box with one label per role and per-repo
workflows targeting the label."* `gate.yml` selects its runner with

```
runs-on: [self-hosted, cx, role-<ROLE>]
```

and `<ROLE>` is one of three, taken from what #1589's axes say a repository is made of and how
it is gated:

| Role | Which repositories | What the box must have |
|---|---|---|
| `v-toolchain` | the nine repositories that carry V — the two rings and the seven V platform products (#1589, "By what it is made of": *"V is in exactly nine repos … only those need the V fork"*) | the V fork at the pinned commit, a C toolchain, a build cache |
| `cx-release` | every repository that runs on a released `cx` — the five CX platform packages, the four active bindings, the plumbing repositories | a released `cx` on `PATH`, and nothing else |
| `union` | `cx` alone — the migration lane (#1589, "By gate": *"The union runs in `cx` when a pin advances; it is on nobody's path"*) | everything the `v-toolchain` boxes have, and the time |

**The enumeration of the three roles is this template's, not a decision.** #1589's integration
model states that each repository *"runs only its own tests against pinned releases, on its own
runner"* and #1591 states *"one label per role"*, but neither names the roles; #1591 records the
per-machine runner model as *"operational, not a decision of this page"*. So these three names
are a proposal the workflows are written against and the integrator can rename in one place.

## What the template does NOT solve

`make corpus` refuses. A `.cxd` corpus is graded by the V fixture grader, which `registry/
repos.cxd` allocates to `cx-core-data`, and a released `cx` has no verb that grades a corpus —
so a pure-CX repository has no way to grade its own corpus today. The refusal is deliberate: a
skipped grade and a green grade must not look alike. The letter in
`_gate_evidence/pipeline_template/RESULTS.md` sets out the options and their consequences; until
one is taken, a pure-CX repository's corpus is graded where the grader is, in `cx`'s union on
pin advance.
