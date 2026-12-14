package main

// The launcher starts holders for other agentmux processes. The agent then
// runs in the login session of the launcher, not in the session of the
// process that asked for it.
//
// This matters on a Mac. An agent started over ssh is outside the desktop
// session: it cannot open windows, capture the screen, or (often) read the
// login keychain. Start `agentmux launcher` in a terminal on the desktop.
// After that, agents whose config has "gui": true are started by the
// launcher, also when `agentmux new` (or a restart) runs over ssh.
//
// The launcher only starts holders of sessions that already exist. A
// request names a session id and nothing else, so a client cannot make it
// run any other command.

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

type launchRequest struct {
	Spawn string `json:"spawn"` // session id
}

type launchReply struct {
	OK    bool   `json:"ok,omitempty"`
	Error string `json:"error,omitempty"`
}

var sessionIDPattern = regexp.MustCompile(`^[0-9a-f]{8}$`)

// launcherSock is the launcher's socket for this AGENTMUX_HOME. Each home
// has its own launcher, so tests and a second home do not reach the
// launcher of the real one.
func launcherSock() string {
	sum := sha256.Sum256([]byte(home()))
	return filepath.Join(socketDir(), "launcher-"+hex.EncodeToString(sum[:4])+".sock")
}

func cmdLauncher(args []string) error {
	if len(args) > 0 {
		return fmt.Errorf("launcher takes no arguments")
	}
	if err := ensureSocketDir(); err != nil {
		return err
	}
	sock := launcherSock()
	lock, err := os.OpenFile(strings.TrimSuffix(sock, ".sock")+".lock", os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return errors.New("a launcher is already running for " + home())
	}
	_ = os.Remove(sock)
	ln, err := net.Listen("unix", sock)
	if err != nil {
		return err
	}
	_ = os.Chmod(sock, 0o600)

	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	go func() {
		<-sigs
		ln.Close()
	}()
	defer os.Remove(sock)

	fmt.Printf("agentmux launcher: starting \"gui\" agents of %s in this login session (pid %d). Ctrl-C stops it;\n"+
		"agents already started keep running.\n", home(), os.Getpid())
	serveLauncher(ln, launchHolder)
	fmt.Println("agentmux launcher: stopped")
	return nil
}

// launchHolder starts a holder as a child of the launcher. The launcher
// waits for it so it does not stay a zombie.
func launchHolder(s *Session) error {
	cmd, err := startHolderProcess(s)
	if err != nil {
		return err
	}
	fmt.Printf("%s started %s (%s, agent %s) in %s\n",
		time.Now().Format("15:04:05"), s.ID, orDash(s.Name), s.Agent, s.Cwd)
	go func() {
		err := cmd.Wait()
		status := "exited"
		if err != nil {
			status = err.Error()
		}
		fmt.Printf("%s holder of %s %s\n", time.Now().Format("15:04:05"), s.ID, status)
	}()
	return nil
}

// serveLauncher answers requests until ln is closed.
func serveLauncher(ln net.Listener, spawn func(*Session) error) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		go func() {
			defer conn.Close()
			_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
			reply := handleLaunch(conn, spawn)
			_ = json.NewEncoder(conn).Encode(reply)
		}()
	}
}

func handleLaunch(conn net.Conn, spawn func(*Session) error) launchReply {
	fail := func(f string, a ...any) launchReply { return launchReply{Error: fmt.Sprintf(f, a...)} }
	uc, ok := conn.(*net.UnixConn)
	if !ok {
		return fail("not a unix socket")
	}
	uid, err := peerUID(uc)
	if err != nil {
		return fail("cannot check the caller: %v", err)
	}
	if uid != os.Getuid() {
		return fail("the caller is not the launcher's user")
	}
	line, err := bufio.NewReader(conn).ReadBytes('\n')
	if err != nil {
		return fail("read request: %v", err)
	}
	var req launchRequest
	if err := json.Unmarshal(line, &req); err != nil {
		return fail("bad request: %v", err)
	}
	if !sessionIDPattern.MatchString(req.Spawn) {
		return fail("bad session id %q", req.Spawn)
	}
	s, err := loadSession(req.Spawn)
	if err != nil {
		return fail("no session %s", req.Spawn)
	}
	if err := spawn(s); err != nil {
		return fail("start holder: %v", err)
	}
	return launchReply{OK: true}
}

func launcherRunning() bool {
	conn, err := net.DialTimeout("unix", launcherSock(), time.Second)
	if err != nil {
		return false
	}
	conn.Close()
	return true
}

// askLauncher asks the running launcher to start the session's holder. It
// returns once the launcher has started the process; the caller waits for
// the holder's socket.
func askLauncher(s *Session) error {
	conn, err := net.DialTimeout("unix", launcherSock(), time.Second)
	if err != nil {
		return fmt.Errorf("agent %q runs in the desktop session, and no launcher is running: "+
			"start `agentmux launcher` in a terminal on this machine's desktop", s.Agent)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(15 * time.Second))
	if err := json.NewEncoder(conn).Encode(launchRequest{Spawn: s.ID}); err != nil {
		return fmt.Errorf("launcher: %w", err)
	}
	var reply launchReply
	if err := json.NewDecoder(conn).Decode(&reply); err != nil {
		return fmt.Errorf("launcher: no answer: %w", err)
	}
	if !reply.OK {
		return fmt.Errorf("launcher: %s", reply.Error)
	}
	return nil
}

// startHolderProcess runs `agentmux holder <id>` in its own session, with
// its output in the session's holder.log.
func startHolderProcess(s *Session) (*exec.Cmd, error) {
	exe, err := os.Executable()
	if err != nil {
		return nil, err
	}
	logf, err := os.OpenFile(s.Path("holder.log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return nil, err
	}
	defer logf.Close()
	devnull, err := os.Open(os.DevNull)
	if err != nil {
		return nil, err
	}
	defer devnull.Close()
	cmd := exec.Command(exe, "holder", s.ID)
	cmd.Dir = s.Cwd
	cmd.Stdin, cmd.Stdout, cmd.Stderr = devnull, logf, logf
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	return cmd, nil
}
