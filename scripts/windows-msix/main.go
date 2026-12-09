// MSIX entry point. The package already contains the server, tray script, and config
// next to this executable. Windows creates the Start Menu entry from the manifest.
//go:build windows

package main

import (
	"bytes"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const (
	errLogName       = "MyHomeGames-msix-launcher.log"
	instanceMutexName = `Local\MyHomeGames-Server-Tray`
	defaultHTTPPort  = "4000"
)

var envPortRe = regexp.MustCompile(`(?m)^\s*(?:HTTP_PORT|PORT)\s*=\s*(\d+)\s*$`)

func showMsg(title, text string) {
	user32 := syscall.NewLazyDLL("user32.dll")
	messageBox := user32.NewProc("MessageBoxW")
	t, err := syscall.UTF16PtrFromString(title)
	if err != nil {
		return
	}
	m, err := syscall.UTF16PtrFromString(text)
	if err != nil {
		return
	}
	messageBox.Call(0, uintptr(unsafe.Pointer(m)), uintptr(unsafe.Pointer(t)), 0)
}

func localAppData() string {
	d := os.Getenv("LOCALAPPDATA")
	if d == "" {
		return os.TempDir()
	}
	return d
}

func dataDir() string {
	return filepath.Join(localAppData(), "MyHomeGames")
}

func appendErrorLog(section, body string) {
	dir := dataDir()
	_ = os.MkdirAll(dir, 0755)
	f, err := os.OpenFile(filepath.Join(dir, errLogName), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0644)
	if err != nil {
		return
	}
	defer f.Close()
	ts := time.Now().Format(time.RFC3339)
	_, _ = fmt.Fprintf(f, "==== %s ====\n[%s]\n%s\n\n", ts, section, body)
}

func startServer(dir string) (*exec.Cmd, error) {
	var exe string
	for _, name := range []string{
		"myhomegames-server-win-x64.exe",
		"myhomegames-server-node18-win-x64.exe",
		"myhomegames-server.exe",
	} {
		candidate := filepath.Join(dir, name)
		if _, err := os.Stat(candidate); err == nil {
			exe = candidate
			break
		}
	}
	if exe == "" {
		return nil, fmt.Errorf("server executable not found in %s", dir)
	}
	cmd := exec.Command(exe)
	cmd.Dir = dir
	cmd.SysProcAttr = &syscall.SysProcAttr{
		HideWindow:    true,
		CreationFlags: 0x08000000, // CREATE_NO_WINDOW
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	return cmd, nil
}

func packageDir() (string, error) {
	exe, err := os.Executable()
	if err != nil {
		return "", err
	}
	if resolved, err := filepath.EvalSymlinks(exe); err == nil {
		exe = resolved
	}
	return filepath.Dir(exe), nil
}

// trySingleInstance uses a named Windows mutex so a reboot / crash cannot leave a
// stale lock file. Returns release + true when this process owns the instance.
func trySingleInstance() (release func(), ok bool) {
	kernel32 := syscall.NewLazyDLL("kernel32.dll")
	createMutex := kernel32.NewProc("CreateMutexW")
	closeHandle := kernel32.NewProc("CloseHandle")
	setLastError := kernel32.NewProc("SetLastError")
	name, err := syscall.UTF16PtrFromString(instanceMutexName)
	if err != nil {
		return nil, false
	}
	_, _, _ = setLastError.Call(0)
	handle, _, lastErr := createMutex.Call(0, 0, uintptr(unsafe.Pointer(name)))
	if handle == 0 {
		return nil, false
	}
	const errorAlreadyExists = syscall.Errno(183)
	if lastErr == errorAlreadyExists {
		_, _, _ = closeHandle.Call(handle)
		return nil, false
	}
	return func() { _, _, _ = closeHandle.Call(handle) }, true
}

func readHTTPPort(dir string) string {
	for _, name := range []string{"MyHomeGames.env", ".env"} {
		data, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			continue
		}
		m := envPortRe.FindSubmatch(data)
		if len(m) == 2 {
			return string(m[1])
		}
	}
	return defaultHTTPPort
}

func serverListening(port string) bool {
	port = strings.TrimSpace(port)
	if port == "" {
		port = defaultHTTPPort
	}
	conn, err := net.DialTimeout("tcp", "127.0.0.1:"+port, 400*time.Millisecond)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

func findListeningPID(port string) int {
	port = strings.TrimSpace(port)
	if port == "" {
		port = defaultHTTPPort
	}
	script := fmt.Sprintf(
		"$c = Get-NetTCPConnection -LocalPort %s -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1; if ($c) { $c.OwningProcess; exit 0 }; netstat -ano -p tcp 2>$null | ForEach-Object { if ($_ -match 'LISTENING' -and $_ -match ':%s\\s+' -and $_ -match '(\\d+)\\s*$') { $Matches[1]; break } }",
		port, port,
	)
	out, err := exec.Command("powershell.exe", "-NoProfile", "-Command", script).Output()
	if err != nil {
		return 0
	}
	var pid int
	if _, err := fmt.Sscanf(strings.TrimSpace(string(out)), "%d", &pid); err != nil || pid <= 0 {
		return 0
	}
	return pid
}

func main() {
	dir, err := packageDir()
	if err != nil {
		showMsg("MyHomeGames Server", "Could not locate the installed package:\n"+err.Error())
		return
	}

	if err := os.MkdirAll(dataDir(), 0755); err != nil {
		showMsg("MyHomeGames Server", "Could not create data folder:\n"+err.Error())
		return
	}

	// Drop legacy file locks left by older builds (survive reboot and scare users).
	_ = os.Remove(filepath.Join(dataDir(), ".msix-tray.lock"))

	release, ok := trySingleInstance()
	if !ok {
		// Another tray/launcher is already active — exit quietly.
		return
	}
	defer release()

	ps1 := filepath.Join(dir, "MyHomeGames-Server-Tray.ps1")
	if _, err := os.Stat(ps1); err != nil {
		msg := "Missing MyHomeGames-Server-Tray.ps1 in the package:\n" + dir
		appendErrorLog("Missing PS1", msg)
		showMsg("MyHomeGames Server", msg)
		return
	}

	port := readHTTPPort(dir)
	var server *exec.Cmd
	env := os.Environ()

	if serverListening(port) {
		// Already answering — do not spawn a second process; tray attaches by PID/port.
		if serverPID := findListeningPID(port); serverPID > 0 {
			env = append(env, fmt.Sprintf("MYGAMES_SERVER_PID=%d", serverPID))
		}
	} else {
		// PowerShell is outside the package, so it cannot CreateProcess another exe
		// under WindowsApps (Win32 error 5, access denied). This entry process can.
		server, err = startServer(dir)
		if err != nil {
			appendErrorLog("Server process", err.Error())
			showMsg("MyHomeGames Server", "Could not start server:\n"+err.Error()+
				"\n\nDetails:\n"+filepath.Join(dataDir(), errLogName))
			return
		}
		env = append(env, fmt.Sprintf("MYGAMES_SERVER_PID=%d", server.Process.Pid))
		defer func() {
			if server.Process != nil {
				_ = server.Process.Kill()
			}
		}()
	}

	cmd := exec.Command(
		"powershell.exe",
		"-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", ps1,
	)
	cmd.Dir = dir
	cmd.Env = env
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	var stderr, stdout bytes.Buffer
	cmd.Stderr = &stderr
	cmd.Stdout = &stdout
	if err := cmd.Run(); err != nil {
		detail := stderr.String() + stdout.String()
		logBody := err.Error()
		if detail != "" {
			logBody = "STDERR/STDOUT:\n" + detail + "\n\nGo error: " + err.Error()
		}
		appendErrorLog("Tray launcher", logBody)
		showMsg("MyHomeGames Server", "Could not start the tray launcher.\n\n"+err.Error()+
			"\n\nDetails:\n"+filepath.Join(dataDir(), errLogName))
	}
}
