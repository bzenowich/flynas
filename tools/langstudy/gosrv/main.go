// gosrv: language-study file server in Go (net/http, no cgo).
// PUT /f/NAME streams the body to DIR/NAME while hashing it with BLAKE3
// (github.com/zeebo/blake3, pure Go + asm; Go on dragonfly/arm64 has no cgo,
// so the C+NEON code cannot be linked). GET /f/NAME uses http.ServeContent,
// which sends regular files with sendfile(2) and handles Range.
package main

import (
	"encoding/hex"
	"flag"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/zeebo/blake3"
)

var dir string
var bufs = sync.Pool{New: func() any { b := make([]byte, 256<<10); return &b }}

func handler(w http.ResponseWriter, r *http.Request) {
	name := strings.TrimPrefix(r.URL.Path, "/f/")
	if name == "" || strings.ContainsAny(name, "/\\") || name[0] == '.' {
		http.Error(w, "bad name", 400)
		return
	}
	path := filepath.Join(dir, name)
	switch r.Method {
	case http.MethodPut:
		tmp := path + ".part"
		f, err := os.Create(tmp)
		if err != nil {
			http.Error(w, err.Error(), 500)
			return
		}
		h := blake3.New()
		bp := bufs.Get().(*[]byte)
		n, err := io.CopyBuffer(io.MultiWriter(f, h), r.Body, *bp)
		bufs.Put(bp)
		if cerr := f.Close(); err == nil {
			err = cerr
		}
		if err == nil {
			err = os.Rename(tmp, path)
		}
		if err != nil {
			os.Remove(tmp)
			http.Error(w, err.Error(), 500)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		io.WriteString(w, `{"size":`+itoa(n)+`,"blake3":"`+hex.EncodeToString(h.Sum(nil))+`"}`)
	case http.MethodGet, http.MethodHead:
		f, err := os.Open(path)
		if err != nil {
			http.Error(w, "not found", 404)
			return
		}
		defer f.Close()
		st, _ := f.Stat()
		w.Header().Set("Content-Type", "application/octet-stream")
		http.ServeContent(w, r, "", st.ModTime(), f)
	default:
		http.Error(w, "method", 405)
	}
}

func itoa(n int64) string {
	var b [20]byte
	i := len(b)
	for {
		i--
		b[i] = byte('0' + n%10)
		n /= 10
		if n == 0 {
			break
		}
	}
	return string(b[i:])
}

func main() {
	addr := flag.String("addr", ":18091", "listen address")
	flag.StringVar(&dir, "dir", "/data/r6pi/langtest", "storage directory")
	flag.Parse()
	os.MkdirAll(dir, 0755)
	http.HandleFunc("/f/", handler)
	log.Printf("gosrv on %s, dir %s", *addr, dir)
	log.Fatal(http.ListenAndServe(*addr, nil))
}
