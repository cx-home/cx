// binary-trees, fair twin of cx-examples benchmarks/binary-trees/binary-trees.cx:
// the game's Go #1 (binarytrees.go) unchanged, except that the depth lines run
// in parallel, one goroutine per depth — the same split as the cx port's [par]
// over depths (and the game's own parallel Go entries).
package main

import (
	"flag"
	"fmt"
	"strconv"
	"sync"
)

type Node struct{ left, right *Node }

func bottomUpTree(depth int) *Node {
	if depth <= 0 {
		return &Node{}
	}
	return &Node{bottomUpTree(depth - 1), bottomUpTree(depth - 1)}
}

func (n *Node) itemCheck() int {
	if n.left == nil {
		return 1
	}
	return 1 + n.left.itemCheck() + n.right.itemCheck()
}

const minDepth = 4

func main() {
	flag.Parse()
	n := 0
	if flag.NArg() > 0 {
		n, _ = strconv.Atoi(flag.Arg(0))
	}
	maxDepth := n
	if minDepth+2 > n {
		maxDepth = minDepth + 2
	}
	stretchDepth := maxDepth + 1
	check := bottomUpTree(stretchDepth).itemCheck()
	fmt.Printf("stretch tree of depth %d\t check: %d\n", stretchDepth, check)

	longLivedTree := bottomUpTree(maxDepth)

	lines := make([]string, maxDepth+1)
	var wg sync.WaitGroup
	for depth := minDepth; depth <= maxDepth; depth += 2 {
		wg.Add(1)
		go func(depth int) {
			defer wg.Done()
			iterations := 1 << uint(maxDepth-depth+minDepth)
			c := 0
			for i := 1; i <= iterations; i++ {
				c += bottomUpTree(depth).itemCheck()
			}
			lines[depth] = fmt.Sprintf("%d\t trees of depth %d\t check: %d\n", iterations, depth, c)
		}(depth)
	}
	wg.Wait()
	for depth := minDepth; depth <= maxDepth; depth += 2 {
		fmt.Print(lines[depth])
	}
	fmt.Printf("long lived tree of depth %d\t check: %d\n", maxDepth, longLivedTree.itemCheck())
}
