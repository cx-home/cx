/* k-nucleotide — "same" twin of the cx port (cx-examples cdcdbb26 benchmarks/k-nucleotide/k-nucleotide.cx,
   unchanged since f3b0112c), written for cx-private#2121's APPLES-CHECK (design-private2121f, 12-05).
   The cx program's algorithm, step for step:
   - read stdin a line at a time; skip to the '>THREE' header; join the lines up to the next header; upper-case
     the joined string (one byte per base, as cx keeps it; the
     buffer sized from the file once and upper-cased in place, as cx's native read does);
   - seven reports, ONE goroutine each (cx: [?map (1, 2, GGT…) [par]] = 7 items on 7 native workers);
   - the two frequency tables: group the k-letter windows of the string, order by count desc then window desc,
     percentage of all windows to three places (cx: [?for [in $m [$str:windows $dna $k]] [group-by $m] …]);
   - each of the five sequences: count the windows of its length EQUAL to it — no table (cx: [$count [?for … [where
     [= $m $s]]]]).
   KN_PACK=1: the frequency tables key on the window's bytes packed into one uint64 (what cx's native build generates
   for windows of <= 8 bytes, cx-core-code fa2ccd133); default: the window string as the map key. */
package main

import (
	"bufio"
	"bytes"
	"fmt"
	"os"
	"sort"
	"sync"
)

func readDNA() []byte {
	r := bufio.NewReaderSize(os.Stdin, 1<<20)
	var seq []byte
	if fi, err := os.Stdin.Stat(); err == nil && fi.Mode().IsRegular() {
		seq = make([]byte, 0, fi.Size()) // one block sized by the file, as cx's native read sizes its answer
	}
	in := false
	for {
		line, err := r.ReadSlice('\n')
		if len(line) > 0 {
			l := bytes.TrimRight(line, "\n")
			if in {
				if len(l) > 0 && l[0] == '>' {
					break
				}
				seq = append(seq, l...)
			} else if bytes.HasPrefix(l, []byte(">THREE")) {
				in = true
			}
		}
		if err != nil {
			break
		}
	}
	for i, b := range seq { // upper-case in place (the input is ASCII)
		if 'a' <= b && b <= 'z' {
			seq[i] = b - 32
		}
	}
	return seq
}

type kv struct {
	k string
	n int
}

func freq(dna []byte, k int, pack bool) string {
	total := len(dna) - k + 1
	var rows []kv
	if pack && k <= 8 {
		m := map[uint64]int{}
		for i := 0; i < total; i++ {
			var key uint64
			for _, b := range dna[i : i+k] {
				key = key<<8 | uint64(b)
			}
			m[key]++
		}
		for key, n := range m {
			b := make([]byte, k)
			for j := k - 1; j >= 0; j-- {
				b[j] = byte(key)
				key >>= 8
			}
			rows = append(rows, kv{string(b), n})
		}
	} else {
		m := map[string]int{}
		for i := 0; i < total; i++ {
			m[string(dna[i:i+k])]++
		}
		for s, n := range m {
			rows = append(rows, kv{s, n})
		}
	}
	sort.Slice(rows, func(i, j int) bool {
		if rows[i].n != rows[j].n {
			return rows[i].n > rows[j].n
		}
		return rows[i].k > rows[j].k
	})
	var out bytes.Buffer
	for _, r := range rows {
		fmt.Fprintf(&out, "%s %.3f\n", r.k, float64(100*r.n)/float64(total))
	}
	out.WriteString("\n")
	return out.String()
}

func occurrences(dna []byte, s string) string {
	k := len(s)
	t := []byte(s)
	n := 0
	for i := 0; i+k <= len(dna); i++ {
		if bytes.Equal(dna[i:i+k], t) {
			n++
		}
	}
	return fmt.Sprintf("%d\t%s\n", n, s)
}

func main() {
	pack := os.Getenv("KN_PACK") == "1"
	dna := readDNA()
	wanted := []string{"GGT", "GGTA", "GGTATT", "GGTATTTTAATT", "GGTATTTTAATTTATAGT"}
	out := make([]string, 7)
	var wg sync.WaitGroup
	for j := 0; j < 7; j++ {
		wg.Add(1)
		go func(j int) {
			defer wg.Done()
			if j < 2 {
				out[j] = freq(dna, j+1, pack)
			} else {
				out[j] = occurrences(dna, wanted[j-2])
			}
		}(j)
	}
	wg.Wait()
	w := bufio.NewWriter(os.Stdout)
	for _, s := range out {
		w.WriteString(s)
	}
	w.Flush()
}
