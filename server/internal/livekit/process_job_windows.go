//go:build windows

package livekit

import (
	"errors"
	"os/exec"
	"sync"
	"unsafe"

	"golang.org/x/sys/windows"
)

type processJob struct {
	handle windows.Handle
	once   sync.Once
	err    error
}

func newProcessJob() (processJob, error) {
	handle, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return processJob{}, err
	}
	info := windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION{}
	info.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	_, err = windows.SetInformationJobObject(
		handle,
		windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&info)),
		uint32(unsafe.Sizeof(info)),
	)
	if err != nil {
		_ = windows.CloseHandle(handle)
		return processJob{}, err
	}
	return processJob{handle: handle}, nil
}

func (j processJob) Assign(cmd *exec.Cmd) error {
	if j.handle == 0 || cmd == nil || cmd.Process == nil {
		return errors.New("invalid job or process")
	}
	process, err := windows.OpenProcess(
		windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE,
		false,
		uint32(cmd.Process.Pid),
	)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(process)
	return windows.AssignProcessToJobObject(j.handle, process)
}

func (j processJob) Terminate() error {
	if j.handle == 0 {
		return nil
	}
	return windows.TerminateJobObject(j.handle, 1)
}

func (j *processJob) Close() error {
	if j == nil || j.handle == 0 {
		return nil
	}
	j.once.Do(func() {
		j.err = windows.CloseHandle(j.handle)
		j.handle = 0
	})
	return j.err
}
