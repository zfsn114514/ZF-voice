//go:build !windows

package servicecontrol

// Non-Windows hosts are development/CI environments only; Windows Application
// event logging degrades safely to a no-op without changing host behavior.
func eventLogAvailable() bool { return false }

func installEventSource() error { return ErrEventLogUnsupported }

func removeEventSource() error { return ErrEventLogUnsupported }

func writeEventLog(_ EventLevel, _ EventID, _ string) error { return nil }
