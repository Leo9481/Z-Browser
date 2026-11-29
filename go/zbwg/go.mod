module zbwg

go 1.24

// Pinned (the same wireguard-go revision wireproxy uses). CI runs
// `go mod tidy` against these pins to write go.sum before building.
require golang.zx2c4.com/wireguard v0.0.0-20261024220952-b3bc704ef0ee
