//go:build windows

package ipc_test

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"
	"unsafe"

	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
	"golang.org/x/sys/windows"
)

func randomTestPipeName(t *testing.T) string {
	t.Helper()
	nonce := fmt.Sprintf("%x-%x", time.Now().UnixNano(), os.Getpid())
	return `\\.\pipe\ZFVoiceTest-` + nonce
}

func startPipeServer(t *testing.T, endpoint string) (*ipc.Server, context.CancelFunc, chan error) {
	t.Helper()
	l, err := ipc.Listen(endpoint)
	if err != nil {
		t.Fatalf("ipc.Listen(%q): %v", endpoint, err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	s := ipc.NewServer(ipc.ServerConfig{Version: "win-pipe-test", ServiceMode: "windows-service"})
	if err := s.RegisterAction("test.peer", ipc.ActionSpec{
		Handler: func(ctx context.Context, peer ipc.PeerIdentity, params json.RawMessage) (any, error) {
			return peer, nil
		},
	}); err != nil {
		_ = l.Close()
		cancel()
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- s.Serve(ctx, l) }()
	t.Cleanup(func() {
		cancel()
		_ = l.Close()
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			t.Errorf("pipe server did not stop")
		}
	})
	return s, cancel, done
}

func TestWindowsPipeDACLEndpointSecurity(t *testing.T) {
	endpoint := randomTestPipeName(t)
	l, err := ipc.Listen(endpoint)
	if err != nil {
		t.Fatalf("Listen: %v", err)
	}
	defer l.Close()

	sd, err := windows.GetNamedSecurityInfo(endpoint, windows.SE_FILE_OBJECT, windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		t.Fatalf("GetNamedSecurityInfo on pipe: %v", err)
	}
	control, _, err := sd.Control()
	if err != nil {
		t.Fatal(err)
	}
	if control&windows.SE_DACL_PROTECTED == 0 {
		t.Fatal("pipe DACL is not protected against inherited ACEs")
	}
	dacl, _, err := sd.DACL()
	if err != nil || dacl == nil {
		t.Fatal("pipe DACL missing")
	}
	if dacl.AceCount != 2 {
		t.Fatalf("pipe DACL ACE count = %d, want exactly 2 (SYSTEM + Administrators)", dacl.AceCount)
	}
	seenSY, seenBA := false, false
	for i := uint32(0); i < uint32(dacl.AceCount); i++ {
		var ace *windows.ACCESS_ALLOWED_ACE
		if err := windows.GetAce(dacl, i, &ace); err != nil {
			t.Fatal(err)
		}
		if ace.Header.AceType != windows.ACCESS_ALLOWED_ACE_TYPE {
			t.Fatalf("unexpected ACE type %d on pipe DACL", ace.Header.AceType)
		}
		sid := (*windows.SID)(unsafe.Pointer(&ace.SidStart))
		switch sid.String() {
		case ipc.LocalSystemSID:
			seenSY = true
		case ipc.BuiltinAdminsSID:
			seenBA = true
		default:
			t.Fatalf("unexpected principal %s in pipe DACL", sid.String())
		}
	}
	if !seenSY || !seenBA {
		t.Fatalf("pipe DACL missing SYSTEM or Administrators (SY=%v BA=%v)", seenSY, seenBA)
	}
}

func TestWindowsPipeEndToEndAndVerifiedIdentity(t *testing.T) {
	endpoint := randomTestPipeName(t)
	startPipeServer(t, endpoint)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cli, err := ipc.DialClient(ctx, endpoint, "win-test")
	if err != nil {
		t.Fatalf("DialClient: %v", err)
	}
	defer cli.Close()

	var info map[string]any
	if err := cli.Call(ctx, "host.info", nil, &info); err != nil {
		t.Fatalf("host.info over pipe: %v", err)
	}
	if info["version"] != "win-pipe-test" || info["service_mode"] != "windows-service" {
		t.Fatalf("unexpected host.info: %+v", info)
	}

	var peer ipc.PeerIdentity
	if err := cli.Call(ctx, "test.peer", map[string]string{}, &peer); err != nil {
		t.Fatalf("test.peer: %v", err)
	}
	if peer.PID != uint32(os.Getpid()) {
		t.Fatalf("server observed peer PID %d, want client PID %d", peer.PID, os.Getpid())
	}
	var myTok windows.Token
	if err := windows.OpenProcessToken(windows.CurrentProcess(), windows.TOKEN_QUERY, &myTok); err != nil {
		t.Fatal(err)
	}
	defer myTok.Close()
	u, err := myTok.GetTokenUser()
	if err != nil {
		t.Fatal(err)
	}
	if peer.UserSID != u.User.Sid.String() {
		t.Fatalf("server observed UserSID %s, want %s", peer.UserSID, u.User.Sid.String())
	}
	if !peer.IsAdmin {
		t.Fatal("expected elevated Administrator test process to be IsAdmin")
	}
	if !strings.Contains(strings.ToLower(peer.ImagePath), ".exe") {
		t.Fatalf("expected process image path from kernel, got %q", peer.ImagePath)
	}
}

func TestWindowsPipeRejectsAnonymousAndIdentificationClients(t *testing.T) {
	endpoint := randomTestPipeName(t)
	startPipeServer(t, endpoint)

	cases := map[string]uint32{
		"anonymous":      windows.SECURITY_SQOS_PRESENT | windows.SECURITY_ANONYMOUS,
		"identification": windows.SECURITY_SQOS_PRESENT | windows.SECURITY_IDENTIFICATION,
	}
	for name, sqos := range cases {
		t.Run(name, func(t *testing.T) {
			namePtr, err := windows.UTF16PtrFromString(endpoint)
			if err != nil {
				t.Fatal(err)
			}
			h, err := windows.CreateFile(namePtr, windows.GENERIC_READ|windows.GENERIC_WRITE, 0, nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL|sqos, 0)
			if err != nil {
				t.Fatalf("CreateFile: %v", err)
			}
			f := os.NewFile(uintptr(h), endpoint)
			cli := ipc.NewClientOverStream(f, "sqos-client")
			defer cli.Close()
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			err = cli.Handshake(ctx)
			if err == nil {
				t.Fatalf("%s client unexpectedly completed authenticated handshake", name)
			}
			var ipcErr *ipc.Error
			if errors.As(err, &ipcErr) {
				if ipcErr.Code != ipc.ErrForbidden {
					t.Fatalf("expected forbidden, got code=%s msg=%s", ipcErr.Code, ipcErr.Message)
				}
			}
			// Connection must not be usable for further calls.
			if err2 := cli.Call(ctx, "host.info", nil, nil); err2 == nil {
				t.Fatal("client performed Call after rejected SQOS handshake")
			}
		})
	}
}

// TestPipeRestrictedChildHelper runs in a child process to prove Windows kernel
// DACL denies non-elevated restricted tokens at pipe-open time.
func TestPipeRestrictedChildHelper(t *testing.T) {
	if os.Getenv("ZFVOICE_PIPE_HELPER") != "1" {
		t.Skip("helper invoked by parent test")
	}
	endpoint := os.Getenv("ZFVOICE_PIPE_ENDPOINT")
	namePtr, err := windows.UTF16PtrFromString(endpoint)
	if err != nil {
		t.Fatal(err)
	}

	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	var procTok windows.Token
	if err := windows.OpenProcessToken(windows.CurrentProcess(), windows.TOKEN_QUERY|windows.TOKEN_DUPLICATE, &procTok); err != nil {
		t.Fatalf("OpenProcessToken: %v", err)
	}
	defer procTok.Close()

	adminSID, err := windows.StringToSid(ipc.BuiltinAdminsSID)
	if err != nil {
		t.Fatal(err)
	}
	disableSids := [1]windows.SIDAndAttributes{{
		Sid:        adminSID,
		Attributes: windows.SE_GROUP_USE_FOR_DENY_ONLY,
	}}

	advapi := windows.NewLazySystemDLL("advapi32.dll")
	procCreateRestrictedToken := advapi.NewProc("CreateRestrictedToken")
	procImpersonateLoggedOnUser := advapi.NewProc("ImpersonateLoggedOnUser")

	const (
		luaToken            = 0x00000001
		disableMaxPrivilege = 0x00000002
	)
	var restrictedTok windows.Handle
	r1, _, e1 := syscall.SyscallN(
		procCreateRestrictedToken.Addr(),
		uintptr(procTok),
		uintptr(luaToken|disableMaxPrivilege),
		1,
		uintptr(unsafe.Pointer(&disableSids[0])),
		0, 0, 0, 0,
		uintptr(unsafe.Pointer(&restrictedTok)),
	)
	if r1 == 0 {
		t.Fatalf("CreateRestrictedToken failed: %v", e1)
	}
	defer windows.CloseHandle(restrictedTok)

	var impTok windows.Token
	if err := windows.DuplicateTokenEx(
		windows.Token(restrictedTok),
		windows.TOKEN_IMPERSONATE|windows.TOKEN_QUERY,
		nil,
		windows.SecurityImpersonation,
		uint32(windows.TokenImpersonation),
		&impTok,
	); err != nil {
		t.Fatalf("DuplicateTokenEx: %v", err)
	}
	defer impTok.Close()

	r1, _, e2 := syscall.Syscall(procImpersonateLoggedOnUser.Addr(), 1, uintptr(impTok), 0, 0)
	if r1 == 0 {
		t.Fatalf("ImpersonateLoggedOnUser failed: %v", e2)
	}
	defer windows.RevertToSelf()

	h, openErr := windows.CreateFile(namePtr, windows.GENERIC_READ|windows.GENERIC_WRITE, 0, nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0)
	if openErr == nil {
		_ = windows.CloseHandle(h)
		t.Fatal("SECURITY FAILURE: non-elevated restricted child opened admin-only pipe")
	}
	if !errors.Is(openErr, windows.ERROR_ACCESS_DENIED) {
		t.Fatalf("expected ERROR_ACCESS_DENIED from pipe DACL, got: %v", openErr)
	}
	fmt.Println("KERNEL_DACL_DENIED_OK")
}

func TestWindowsPipeKernelDeniesNonElevatedProcess(t *testing.T) {
	endpoint := randomTestPipeName(t)
	startPipeServer(t, endpoint)

	cmd := exec.Command(os.Args[0], "-test.run=^TestPipeRestrictedChildHelper$", "-test.v")
	cmd.Env = append(os.Environ(),
		"ZFVOICE_PIPE_HELPER=1",
		"ZFVOICE_PIPE_ENDPOINT="+endpoint,
	)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("restricted child failed: %v\n%s", err, string(out))
	}
	if !strings.Contains(string(out), "KERNEL_DACL_DENIED_OK") {
		t.Fatalf("missing denial proof marker in child output:\n%s", string(out))
	}
}

func TestWindowsPipeRestartCleanupAndAntiSquatting(t *testing.T) {
	endpoint := randomTestPipeName(t)

	for i := 0; i < 8; i++ {
		l, err := ipc.Listen(endpoint)
		if err != nil {
			t.Fatalf("iteration %d Listen: %v", i, err)
		}
		ctx, cancel := context.WithCancel(context.Background())
		s := ipc.NewServer(ipc.ServerConfig{Version: fmt.Sprintf("iter-%d", i)})
		done := make(chan error, 1)
		go func() { done <- s.Serve(ctx, l) }()

		// Second listener on the same pipe name must be rejected (anti-squatting).
		if dup, dupErr := ipc.Listen(endpoint); dupErr == nil {
			_ = dup.Close()
			cancel()
			_ = l.Close()
			<-done
			t.Fatalf("duplicate listener on %s succeeded while first was running", endpoint)
		}

		dctx, dcancel := context.WithTimeout(context.Background(), 3*time.Second)
		cli, dErr := ipc.DialClient(dctx, endpoint, "restart-test")
		dcancel()
		if dErr != nil {
			cancel()
			_ = l.Close()
			<-done
			t.Fatalf("iteration %d DialClient: %v", i, dErr)
		}
		var info map[string]any
		if err := cli.Call(context.Background(), "host.info", nil, &info); err != nil {
			t.Fatalf("iteration %d host.info: %v", i, err)
		}
		if info["version"] != fmt.Sprintf("iter-%d", i) {
			t.Fatalf("iteration %d got stale response: %+v", i, info)
		}
		_ = cli.Close()

		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Fatalf("iteration %d Serve error: %v", i, err)
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("iteration %d Serve did not stop within 2s", i)
		}
		_ = l.Close()
	}
}
