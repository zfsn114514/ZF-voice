package livekit

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"time"
)

// ProcessConfig describes one installed LiveKit process. Arguments must be
// supplied as an argument slice; shell command strings are deliberately not used.
type ProcessConfig struct {
	Executable string
	Args       []string
	Dir        string
	Env        []string
	LogPath    string
	MaxLogSize int64
}

// ProcessState is a snapshot of the supervised child process.
type ProcessState struct {
	Running   bool
	PID       int
	StartedAt time.Time
	ExitError string
}

// ProcessManager owns at most one LiveKit child process.
type ProcessManager struct {
	mu        sync.Mutex
	cfg       ProcessConfig
	cmd       *exec.Cmd
	done      chan struct{}
	startedAt time.Time
	exitError string
	logFile   *rotatingLog
	job       *processJob
}

// NewProcessManager validates and prepares a process manager.
func NewProcessManager(cfg ProcessConfig) (*ProcessManager, error) {
	if cfg.Executable == "" || !filepath.IsAbs(cfg.Executable) {
		return nil, errors.New("LiveKit executable must be an absolute path")
	}
	if cfg.LogPath == "" || !filepath.IsAbs(cfg.LogPath) {
		return nil, errors.New("LiveKit log path must be an absolute path")
	}
	if cfg.MaxLogSize <= 0 {
		cfg.MaxLogSize = 16 << 20
	}
	return &ProcessManager{cfg: cfg}, nil
}

// Start starts LiveKit and returns once the operating system has created it.
// It does not imply that the LiveKit API or media ports are ready.
func (m *ProcessManager) Start() error {
	m.mu.Lock()
	defer m.mu.Unlock()

	if m.cmd != nil {
		select {
		case <-m.done:
			// Previous process has exited; a new start is allowed.
		default:
			return errors.New("LiveKit process is already running")
		}
	}

	if err := os.MkdirAll(filepath.Dir(m.cfg.LogPath), 0o700); err != nil {
		return fmt.Errorf("create LiveKit log directory: %w", err)
	}
	job, err := newProcessJob()
	if err != nil {
		return fmt.Errorf("create LiveKit process job: %w", err)
	}
	logFile, err := newRotatingLog(m.cfg.LogPath, m.cfg.MaxLogSize)
	if err != nil {
		_ = job.Close()
		return fmt.Errorf("open LiveKit log: %w", err)
	}

	cmd := exec.Command(m.cfg.Executable, m.cfg.Args...)
	cmd.Dir = m.cfg.Dir
	cmd.Env = append(os.Environ(), m.cfg.Env...)
	cmd.Stdout = logFile
	cmd.Stderr = logFile
	if err := cmd.Start(); err != nil {
		_ = logFile.Close()
		_ = job.Close()
		return fmt.Errorf("start LiveKit process: %w", err)
	}
	if err := job.Assign(cmd); err != nil {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		_ = logFile.Close()
		_ = job.Close()
		return fmt.Errorf("assign LiveKit process to job: %w", err)
	}

	done := make(chan struct{})
	m.cmd = cmd
	m.done = done
	m.startedAt = time.Now().UTC()
	m.exitError = ""
	m.logFile = logFile
	m.job = job

	go func() {
		err := cmd.Wait()
		m.mu.Lock()
		if err != nil {
			m.exitError = err.Error()
		}
		_ = logFile.Close()
		_ = job.Close()
		close(done)
		m.mu.Unlock()
	}()
	return nil
}

// Stop terminates the LiveKit process tree and waits for it to exit.
func (m *ProcessManager) Stop(timeout time.Duration) error {
	m.mu.Lock()
	if m.cmd == nil {
		m.mu.Unlock()
		return nil
	}
	cmd, done := m.cmd, m.done
	select {
	case <-done:
		m.mu.Unlock()
		return nil
	default:
	}
	if cmd.Process == nil {
		m.mu.Unlock()
		return errors.New("LiveKit process has no operating-system process handle")
	}
	job := m.job
	var err error
	if job != nil {
		err = job.Terminate()
	} else {
		err = cmd.Process.Kill()
	}
	m.mu.Unlock()

	if err != nil && !errors.Is(err, os.ErrProcessDone) {
		select {
		case <-done:
			return nil
		default:
			return fmt.Errorf("terminate LiveKit process: %w", err)
		}
	}
	if timeout <= 0 {
		timeout = 10 * time.Second
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-done:
		return nil
	case <-timer.C:
		return errors.New("timed out waiting for LiveKit process to exit")
	}
}

// State returns the current child-process snapshot.
func (m *ProcessManager) State() ProcessState {
	m.mu.Lock()
	defer m.mu.Unlock()

	state := ProcessState{StartedAt: m.startedAt, ExitError: m.exitError}
	if m.cmd == nil || m.cmd.Process == nil {
		return state
	}
	select {
	case <-m.done:
		return state
	default:
		state.Running = true
		state.PID = m.cmd.Process.Pid
		return state
	}
}

type rotatingLog struct {
	mu       sync.Mutex
	path     string
	maxBytes int64
	file     *os.File
	size     int64
}

func newRotatingLog(path string, maxBytes int64) (*rotatingLog, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	file, err := os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return nil, err
	}
	info, err := file.Stat()
	if err != nil {
		_ = file.Close()
		return nil, err
	}
	return &rotatingLog{path: path, maxBytes: maxBytes, file: file, size: info.Size()}, nil
}

func (w *rotatingLog) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()

	if w.size+int64(len(p)) > w.maxBytes {
		if err := w.rotate(); err != nil {
			return 0, err
		}
	}
	n, err := w.file.Write(p)
	w.size += int64(n)
	return n, err
}

func (w *rotatingLog) rotate() error {
	if err := w.file.Close(); err != nil {
		return err
	}
	backup := w.path + ".1"
	_ = os.Remove(backup)
	if err := os.Rename(w.path, backup); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	file, err := os.OpenFile(w.path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	w.file = file
	w.size = 0
	return nil
}

func (w *rotatingLog) Close() error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.file == nil {
		return nil
	}
	err := w.file.Close()
	w.file = nil
	return err
}

var _ io.WriteCloser = (*rotatingLog)(nil)

// Wait blocks until the current process exits or ctx is cancelled.
func (m *ProcessManager) Wait(ctx context.Context) error {
	m.mu.Lock()
	if m.cmd == nil || m.done == nil {
		m.mu.Unlock()
		return errors.New("LiveKit process has not been started")
	}
	done := m.done
	m.mu.Unlock()

	select {
	case <-done:
		m.mu.Lock()
		defer m.mu.Unlock()
		if m.exitError != "" {
			return errors.New(m.exitError)
		}
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}
