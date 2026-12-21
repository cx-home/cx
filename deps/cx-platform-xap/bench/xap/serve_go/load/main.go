// The load generator of the xap-serving row (cx-private#2128): -c keep-alive
// connections, each a closed loop of GET <url>, for -w of warm-up and then -d
// measured. Every response must be 200 with -bytes of body (when given);
// anything else counts as an error. Prints one line:
//
//	[load url= c= d= requests= errors= rps= p50-us= p99-us= max-us=]
package main

import (
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"sync"
	"sync/atomic"
	"time"
)

func main() {
	url := flag.String("url", "http://127.0.0.1:28931/", "page URL")
	conns := flag.Int("c", 64, "connections")
	dur := flag.Duration("d", 10*time.Second, "measured duration")
	warm := flag.Duration("w", 3*time.Second, "warm-up (not recorded)")
	want := flag.Int64("bytes", -1, "expected body bytes (-1: any)")
	flag.Parse()

	var measuring atomic.Bool
	var stop atomic.Bool
	lat := make([][]time.Duration, *conns)
	errs := make([]int, *conns)
	var wg sync.WaitGroup
	for i := 0; i < *conns; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			tr := &http.Transport{MaxIdleConnsPerHost: 1, MaxConnsPerHost: 1, DisableCompression: true}
			cl := &http.Client{Transport: tr, Timeout: 30 * time.Second}
			buf := make([]time.Duration, 0, 1<<16)
			for !stop.Load() {
				t0 := time.Now()
				r, err := cl.Get(*url)
				ok := err == nil
				if ok {
					n, _ := io.Copy(io.Discard, r.Body)
					r.Body.Close()
					ok = r.StatusCode == 200 && (*want < 0 || n == *want)
				}
				el := time.Since(t0)
				if measuring.Load() {
					if ok {
						buf = append(buf, el)
					} else {
						errs[i]++
					}
				}
			}
			lat[i] = buf
		}(i)
	}
	time.Sleep(*warm)
	measuring.Store(true)
	t0 := time.Now()
	time.Sleep(*dur)
	measuring.Store(false)
	el := time.Since(t0)
	stop.Store(true)
	wg.Wait()

	var all []time.Duration
	nerr := 0
	for i := range lat {
		all = append(all, lat[i]...)
		nerr += errs[i]
	}
	if len(all) == 0 {
		fmt.Printf("[load url=%q c=%d requests=0 errors=%d]\n", *url, *conns, nerr)
		os.Exit(1)
	}
	sort.Slice(all, func(a, b int) bool { return all[a] < all[b] })
	q := func(p float64) int64 { return all[int(p*float64(len(all)-1))].Microseconds() }
	fmt.Printf("[load url=%q c=%d d=%s requests=%d errors=%d rps=%.1f p50-us=%d p99-us=%d max-us=%d]\n",
		*url, *conns, el.Round(time.Millisecond), len(all), nerr, float64(len(all))/el.Seconds(), q(0.50), q(0.99), all[len(all)-1].Microseconds())
	if nerr > 0 {
		os.Exit(1)
	}
}
