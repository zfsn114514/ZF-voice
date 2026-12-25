//go:build !windows

package livekit

import (
	"os/exec"
)

type processJob struct{}

func newProcessJob() (*processJob, error) { return &processJob{}, nil }
func (*processJob) Assign(*exec.Cmd) error { return nil }
func (*processJob) Terminate() error { return nil }
func (*processJob) Close() error { return nil }
