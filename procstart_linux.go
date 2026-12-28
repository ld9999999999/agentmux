package main

import (
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
)

// procStart tells pid's process apart from any other that has had, or will
// have, the same pid. id never changes while the process runs. at is its
// start time on the wall clock, which moves if the clock is set, so use it
// only when there is no id to compare.
func procStart(pid int) (id string, at time.Time, err error) {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return "", at, err
	}
	// The second field is the command name in parentheses, and may hold
	// spaces and parentheses itself. The start time is field 22.
	f := strings.Fields(string(b[strings.LastIndexByte(string(b), ')')+1:]))
	if len(f) < 20 {
		return "", at, fmt.Errorf("cannot parse /proc/%d/stat", pid)
	}
	ticks, err := strconv.ParseInt(f[19], 10, 64)
	if err != nil {
		return "", at, err
	}
	// Start times count from boot, so the id also names the boot.
	boot, err := os.ReadFile("/proc/sys/kernel/random/boot_id")
	if err != nil {
		return "", at, err
	}
	stat, err := os.ReadFile("/proc/stat")
	if err != nil {
		return "", at, err
	}
	_, rest, _ := strings.Cut(string(stat), "\nbtime ")
	line, _, _ := strings.Cut(rest, "\n")
	btime, err := strconv.ParseInt(line, 10, 64)
	if err != nil {
		return "", at, err
	}
	// Linux reports these ticks at 100 per second on every platform Go
	// supports.
	at = time.Unix(btime, 0).Add(time.Duration(ticks) * 10 * time.Millisecond)
	return fmt.Sprintf("%s:%d", strings.TrimSpace(string(boot)), ticks), at, nil
}
