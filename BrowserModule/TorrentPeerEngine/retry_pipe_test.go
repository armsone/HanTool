package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The child runs under the production network-denying sandbox profile and reads the private pipe.
func TestRetryCountryReachesSandboxedChild(t *testing.T) {
	if os.Getenv("RETRY_PIPE_CHILD") == "1" {
		if err := readOverlaySession(os.TempDir()); err != nil {
			t.Fatal(err)
		}
		fmt.Printf("COUNTRY=%q\n", overlaySession.country)
		return
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct{ tail, want string }{{"US", `COUNTRY="US"`}, {"", `COUNTRY=""`}, {"1x", `COUNTRY=""`}} {
		r, w, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		w.Write(append(make([]byte, 32+68), c.tail...))
		w.Close()
		child := exec.Command("/usr/bin/sandbox-exec", "-p", fmt.Sprintf(overlaySandbox, fmt.Sprintf("%q", dir), fmt.Sprintf("%q", dir)), exe, "-test.run=^TestRetryCountryReachesSandboxedChild$", "-test.v")
		child.Env = append(os.Environ(), "RETRY_PIPE_CHILD=1")
		child.ExtraFiles = []*os.File{r}
		out, err := child.CombinedOutput()
		r.Close()
		if err != nil || !strings.Contains(string(out), c.want) {
			t.Fatalf("%q: %v %s", c.tail, err, out)
		}
	}
}
