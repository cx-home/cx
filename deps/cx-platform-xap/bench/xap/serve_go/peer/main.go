// The Go peer of the xap-serving row (cx-private#2128): Go net/http +
// html/template, one process, rendering the storefront example's `things`
// records to the page the cx arm serves (bench/xap/serve_storefront.cx):
// the same records, the same markup, byte for byte. The page is rendered
// from the records on every request, as a net/http handler does;
// XS_CACHE=1 renders it once at start and writes those bytes (a context
// arm: the cx arm answers its page from the projection cached at the
// runtime's commit, the render cache of #594).
//
//	XS_RECORDS=100 XS_PORT=28941 ./peer
package main

import (
	"bytes"
	"fmt"
	"html/template"
	"log"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
)

type thing struct{ ID, Owner, Label string }

const page = `<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><title>things — cx-xap</title></head>
<body>
<h1>things</h1>
<main id="things-panel"><table class="things"><tbody>{{range .}}<tr><td>{{.ID}}</td><td>{{.Owner}}</td><td>{{.Label}}</td></tr>{{end}}</tbody></table></main>
</body>
</html>
`

func env(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

func main() {
	k, err := strconv.Atoi(env("XS_RECORDS", "100"))
	if err != nil {
		log.Fatal(err)
	}
	things := make([]thing, 0, k)
	for i := 1; i <= k; i++ {
		things = append(things, thing{
			ID:    fmt.Sprintf("thing-%d", i),
			Owner: fmt.Sprintf("owner-%d", i%10),
			Label: fmt.Sprintf("Thing number %d", i),
		})
	}
	t := template.Must(template.New("page").Parse(page))
	var cached []byte
	if env("XS_CACHE", "") == "1" {
		var b bytes.Buffer
		if err := t.Execute(&b, things); err != nil {
			log.Fatal(err)
		}
		cached = b.Bytes()
	}
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		if cached != nil {
			w.Write(cached)
			return
		}
		if err := t.Execute(w, things); err != nil {
			log.Print(err)
		}
	})
	// The harness ends each server on an alarm (serve_row.sh: perl alarm, then
	// exec). A cx process dies of SIGALRM by default; the Go runtime ignores
	// it unless notified, so the peer ends on it the same way.
	alrm := make(chan os.Signal, 1)
	signal.Notify(alrm, syscall.SIGALRM)
	go func() { <-alrm; os.Exit(142) }()
	addr := "127.0.0.1:" + env("XS_PORT", "28941")
	log.Printf("go peer: serving %d records on http://%s", k, addr)
	log.Fatal(http.ListenAndServe(addr, nil))
}
