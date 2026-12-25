//go:build !windows

package livekit

import (
	"errors"
	"os"
	"os/exec"
)

type processJob struct {
	process *os.Process
}

func newProcessJob() (*processJob, error) { return &processJob{}, nil }

func (j *processJob) Assign(cmd *exec.Cmd) error {
	if j == nil || cmd == nil || cmd.Process == nil {
		return errors.New("invalid process job or process")
	}
	j.process = cmd.Process
	return nil
}

func (j *processJob) Terminate() error {
	if j == nil || j.process == nil {
		return nil
	}
	return j.process.Kill()
}

func (*processJob) Close() error { return nil }
