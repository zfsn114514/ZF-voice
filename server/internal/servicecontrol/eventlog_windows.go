//go:build windows

package servicecontrol

import (
	"errors"
	"strings"

	"golang.org/x/sys/windows/svc/eventlog"
)

const allEventTypes = eventlog.Info | eventlog.Warning | eventlog.Error

func eventLogAvailable() bool { return true }

func installEventSource() error {
	err := eventlog.InstallAsEventCreate(EventSource, allEventTypes)
	if err != nil && strings.Contains(err.Error(), "registry key already exists") {
		return nil
	}
	return err
}

func removeEventSource() error {
	return eventlog.Remove(EventSource)
}

func writeEventLog(level EventLevel, id EventID, msg string) error {
	el, err := eventlog.Open(EventSource)
	if err != nil {
		return err
	}
	defer el.Close()
	switch level {
	case EventInfo:
		return el.Info(uint32(id), msg)
	case EventWarning:
		return el.Warning(uint32(id), msg)
	case EventError:
		return el.Error(uint32(id), msg)
	default:
		return errors.New("invalid Windows event log level")
	}
}
