module nc

go 1.26.0

require github.com/ncruces/go-sqlite3 v0.38.1

require (
	github.com/ncruces/go-sqlite3-wasm/v6 v6.7.35401 // indirect
	github.com/ncruces/julianday v1.0.0 // indirect
	golang.org/x/sys v0.50.0 // indirect
)


// x/sys has no dragonfly/arm64 files. Build with a local copy of
// x/sys v0.50.0 where each *_dragonfly_amd64.go is copied to _arm64
// (sed s/amd64/arm64/) and asm_bsd_arm64.s gets "dragonfly" in its tag:
//   go mod edit -replace golang.org/x/sys=/path/to/xsys
