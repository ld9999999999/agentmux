//go:build !linux && !darwin

package main

import (
	"errors"
	"time"
)

// procStart is not written for this system, so a pid file is trusted
// whenever its pid is running.
func procStart(pid int) (id string, at time.Time, err error) {
	return "", at, errors.New("process start times are not supported on this system")
}
