// mandelbrot, fair twin of cx-examples benchmarks/mandelbrot/mandelbrot.cx: the game's Go #8
// (mandelbrot.go-8.go) per pixel, unchanged; the rows are computed in parallel (a pool of
// GOMAXPROCS goroutines taking rows), as the cx port's [par] over rows; output identical.
package main

import (
	"bufio"
	"flag"
	"fmt"
	"os"
	"runtime"
	"strconv"
	"sync"
	"sync/atomic"
)

func row(y, w, h int, out []byte) {
	const Iter = 50
	const Zero float64 = 0
	const Limit = 2.0
	bitNum := 0
	acc := byte(0)
	k := 0
	for x := 0; x < w; x++ {
		Zr, Zi, Tr, Ti := Zero, Zero, Zero, Zero
		Cr := (2*float64(x)/float64(w) - 1.5)
		Ci := (2*float64(y)/float64(h) - 1.0)
		for i := 0; i < Iter && (Tr+Ti <= Limit*Limit); i++ {
			Zi = 2*Zr*Zi + Ci
			Zr = Tr - Ti + Cr
			Tr = Zr * Zr
			Ti = Zi * Zi
		}
		acc <<= 1
		if Tr+Ti <= Limit*Limit {
			acc |= 0x01
		}
		bitNum++
		if bitNum == 8 {
			out[k] = acc
			k++
			acc = 0
			bitNum = 0
		} else if x == w-1 {
			acc <<= uint(8 - w%8)
			out[k] = acc
			k++
			acc = 0
			bitNum = 0
		}
	}
}

func main() {
	flag.Parse()
	n := 0
	if flag.NArg() > 0 {
		n, _ = strconv.Atoi(flag.Arg(0))
	}
	w, h := n, n
	rb := (w + 7) / 8
	img := make([]byte, rb*h)
	var next int64 = -1
	var wg sync.WaitGroup
	for t := 0; t < runtime.GOMAXPROCS(0); t++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for {
				y := int(atomic.AddInt64(&next, 1))
				if y >= h {
					return
				}
				row(y, w, h, img[y*rb:(y+1)*rb])
			}
		}()
	}
	wg.Wait()
	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	fmt.Fprintf(out, "P4\n%d %d\n", w, h)
	out.Write(img)
}
