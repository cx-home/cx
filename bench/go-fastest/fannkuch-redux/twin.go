// fannkuch-redux, fair twin of cx-examples benchmarks/fannkuch-redux/fannkuch-redux.cx:
// the game's Go #8 (fannkuchredux.go-8.go, the naive transliteration) per permutation —
// copy, count flips by reversing the prefix, incremental next permutation — but the
// n! permutations are split into n blocks of (n-1)! by the first rotation, one goroutine
// each, the same split as the cx port's [par] over its n subtrees. (n-1)! is even for
// n >= 3, so a permutation's parity inside its block is its global parity.
package main

import (
	"flag"
	"fmt"
	"strconv"
	"sync"
)

type tally struct{ checksum, flips int }

func block(n, b int) tally {
	fact := make([]int, n+1)
	fact[0] = 1
	for i := 1; i <= n; i++ {
		fact[i] = fact[i-1] * i
	}
	size := fact[n-1]
	idx := b * size
	perm1 := make([]int, n)
	perm := make([]int, n)
	count := make([]int, n)
	tmp := make([]int, n)
	for i := range perm1 {
		perm1[i] = i
	}
	// permutation number idx, in the game's order (factorial digits, rotations left)
	rem := idx
	for i := n - 1; i > 0; i-- {
		d := rem / fact[i]
		rem = rem % fact[i]
		count[i] = d
		copy(tmp, perm1)
		for j := 0; j <= i; j++ {
			if j+d <= i {
				perm1[j] = tmp[j+d]
			} else {
				perm1[j] = tmp[j+d-i-1]
			}
		}
	}
	t := tally{}
	for k := 0; k < size; k++ {
		copy(perm, perm1)
		f := 0
		for p0 := perm[0]; p0 != 0; p0 = perm[0] {
			for i, j := 0, p0; i < j; i, j = i+1, j-1 {
				perm[i], perm[j] = perm[j], perm[i]
			}
			f++
		}
		if f > t.flips {
			t.flips = f
		}
		if (idx+k)&1 == 0 {
			t.checksum += f
		} else {
			t.checksum -= f
		}
		// next permutation (the game's incremental step, counting up)
		for i := 1; i < n; i++ {
			p0 := perm1[0]
			for j := 0; j < i; j++ {
				perm1[j] = perm1[j+1]
			}
			perm1[i] = p0
			count[i]++
			if count[i] <= i {
				break
			}
			count[i] = 0
		}
	}
	return t
}

func main() {
	flag.Parse()
	n := 7
	if flag.NArg() > 0 {
		n, _ = strconv.Atoi(flag.Arg(0))
	}
	res := make([]tally, n)
	var wg sync.WaitGroup
	for b := 0; b < n; b++ {
		wg.Add(1)
		go func(b int) { defer wg.Done(); res[b] = block(n, b) }(b)
	}
	wg.Wait()
	checksum, flips := 0, 0
	for _, t := range res {
		checksum += t.checksum
		if t.flips > flips {
			flips = t.flips
		}
	}
	fmt.Println(checksum)
	fmt.Printf("Pfannkuchen(%d) = %d\n", n, flips)
}
