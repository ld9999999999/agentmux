//go:build !linux && !darwin

package main

import (
	"errors"
	"net"
)

// peerUID is not written for this system, so the launcher refuses every
// request rather than trust an unknown caller.
func peerUID(c *net.UnixConn) (int, error) {
	return -1, errors.New("peer credentials are not supported on this system")
}
