package main

import (
	"os/exec"
	"syscall"
	"time"
	"unsafe"
)

const createNoWindow = 0x08000000

func hide(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: createNoWindow}
}

// singleInstance uses the same mutex name as the PowerShell daemon, so only one of the two runs.
func singleInstance() bool {
	name, _ := syscall.UTF16PtrFromString(`Local\herdr-always-open`)
	h, _, err := syscall.NewLazyDLL("kernel32.dll").NewProc("CreateMutexW").Call(0, 0, uintptr(unsafe.Pointer(name)))
	return h != 0 && err != syscall.ERROR_ALREADY_EXISTS // the handle is held until we exit
}

const queryLimited = 0x1000 // PROCESS_QUERY_LIMITED_INFORMATION

func processStart(pid int) (time.Time, error) {
	h, err := syscall.OpenProcess(queryLimited, false, uint32(pid))
	if err != nil {
		return time.Time{}, err
	}
	defer syscall.CloseHandle(h)
	var c, e, k, u syscall.Filetime
	if err := syscall.GetProcessTimes(h, &c, &e, &k, &u); err != nil {
		return time.Time{}, err
	}
	return time.Unix(0, c.Nanoseconds()), nil
}

func alive(pid int) bool {
	h, err := syscall.OpenProcess(queryLimited, false, uint32(pid))
	if err != nil {
		return false
	}
	defer syscall.CloseHandle(h)
	var code uint32
	return syscall.GetExitCodeProcess(h, &code) == nil && code == 259 // STILL_ACTIVE
}
