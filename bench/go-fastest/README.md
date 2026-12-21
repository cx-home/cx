# The report card's Go reference programs for five programs

The report card's "cx native vs Go" rows compare `cx build --native` with Go. For binary-trees,
fannkuch-redux, mandelbrot, k-nucleotide and regex-redux, the card first used the Go entries in
cx-examples `benchmarks/<program>/upstream/`. Those are chosen by cx-examples' choice rule, which
takes the simplest single-threaded entry, and regex-redux's is capped at `GOMAXPROCS(4)`. The cx
ports of these programs use `[par]`, so that comparison was not fair to Go
(https://github.com/cx-home/cx-private/issues/2118).

The card now uses the fastest correct Go program for each of these rows. This directory holds the
two candidates the card's read timed for each program. They are kept here and not in cx-examples,
because cx-examples' upstream sync removes any entry its choice rule does not select.

| Program | `game.go` (The Computer Language Benchmarks Game entry, as published) | `twin.go` |
|---|---|---|
| binary-trees | binarytrees Go #2 | the card's Go entry (#1), its depth lines run on one goroutine per depth |
| fannkuch-redux | fannkuchredux Go #3 (it sets `GOMAXPROCS(4)`, as published) | the card's Go entry #8, the permutations split into n blocks by the first rotation, one goroutine each |
| mandelbrot | mandelbrot Go #2 | the card's Go entry #8 per pixel, rows taken by a pool of `GOMAXPROCS` goroutines |
| k-nucleotide | knucleotide Go #7 | the card's Go entry #8, its counting tasks run in parallel |
| regex-redux | regexredux Go #3 | the card's Go entry with the `GOMAXPROCS(4)` cap removed |

## How the entries were chosen

- `game.go` is the fastest Go entry on the game's performance page for the program that builds
  with `CGO_ENABLED=0` and answers byte-equal to the card's Go program. regexredux Go #5 and #4 are
  faster but need PCRE through cgo. mandelbrot Go #4, #3 and #1 are faster but draw a different
  image (md5 differs from the card's Go at N = 200, 2,000 and 16,000), so the next one, Go #2, is used.
- `twin.go` was written by seat pp2117-p1a for the fairness read on
  https://github.com/cx-home/cx-private/issues/2117. Each twin keeps the card's Go algorithm and
  splits the work across cores the way the cx port's `[par]` does.
- For each row, the card's reference is whichever of the two had the lower median wall time in the
  same run, provided all of its answers were md5-equal to the card's Go. Its peak RSS row uses the
  same program. This rule was set in the timing cell's header before the run.

## Build and run

```sh
export GOTOOLCHAIN=local CGO_ENABLED=0 GO111MODULE=off GOFLAGS=
go version            # go1.26.1 darwin/arm64 on box-p
go build -o game.bin game.go
go build -o twin.bin twin.go
./game.bin 21                     # binary-trees, fannkuch-redux (12), mandelbrot (16000)
./game.bin 0 < in25m.fa           # k-nucleotide, regex-redux: fasta's output on stdin
```

The read is the box-p runner cell `box-p-pp2118h.sh`, with its raw log at
`STREAMS-box-p/state/measure/pp2118g/h.rc`. It is a clean re-run of `box-p-pp2118g.sh` (`g.rc`): another
seat ran a hand smoke on box-p for one minute inside g's binary-trees rows. That one cell ran four arms on each row: the card's cx
OUT binaries, the card's Go program, `game.go` and `twin.go`. It ran 5 rounds, interleaved, with
the arm order rotated each round. The card rows carry each row's numbers and provenance.

## k-nucleotide: the same-algorithm Go program (`same.go`)

For k-nucleotide the card's reference is a third program, `k-nucleotide/same.go`, run with
`KN_PACK=1` (https://github.com/cx-home/cx-private/issues/2121). `game.go` and `twin.go` build a
full hash table of every k-mer for each of the five counted sequences. The cx port does not: it
counts the windows equal to the sequence and builds no table. A row that times cx against either
of them compares two different amounts of work.

`same.go` follows the cx port step by step: it reads stdin a line at a time into one buffer sized
from the file, upper-cases it in place, runs the seven reports on seven goroutines, groups the
windows for the two frequency tables, and counts each of the five sequences by comparing every
window with it. With `KN_PACK=1` the frequency tables key on the window packed into one integer,
which is what `cx build --native` generates for windows of 8 bytes or fewer. Without it they key
on the window string, which allocates a string for each window.

```sh
go build -o same.bin k-nucleotide/same.go
KN_PACK=1 ./same.bin < in25m.fa
```

Its answers are md5-equal to the card's Go program at both sizes. The read is the box-p runner cell
`box-p-d2121bar2.sh`, with its raw log at `STREAMS-box-p/state/measure/d2121/bar2.rc`. Every arm of
that cell is started the same way, through `env`, because one more exec is about half a
millisecond at the small size. `game.go` and `twin.go` are timed in the same cell and their
numbers are in the rows' notes.
