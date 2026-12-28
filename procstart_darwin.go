package main

import (
	"fmt"
	"time"

	"golang.org/x/sys/unix"
)

// procStart tells pid's process apart from any other that has had, or will
// have, the same pid. id never changes while the process runs. at is its
// start time on the wall clock. macOS records it once, when the process
// starts, so it also serves as the id.
func procStart(pid int) (id string, at time.Time, err error) {
	kp, err := unix.SysctlKinfoProc("kern.proc.pid", pid)
	if err != nil {
		return "", at, err
	}
	tv := kp.Proc.P_starttime
	return fmt.Sprintf("%d.%06d", tv.Sec, tv.Usec), time.Unix(tv.Unix()), nil
}
