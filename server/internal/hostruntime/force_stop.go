package hostruntime

import (
	"sync"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/livekit"
)

// A LiveKit ProcessManager terminates the entire Windows Job Object on Stop.
// Registering it lets the shutdown coordinator force-terminate the child tree
// even if the supervisor goroutine fails to exit within its timeout.
var (
	liveKitForceStopMu sync.Mutex
	liveKitForceStop   func(time.Duration) error
)

func registerLiveKitForceStop(process *livekit.ProcessManager) func() {
	if process == nil {
		return func() {}
	}
	liveKitForceStopMu.Lock()
	liveKitForceStop = process.Stop
	liveKitForceStopMu.Unlock()
	return func() {
		liveKitForceStopMu.Lock()
		if liveKitForceStop != nil {
			liveKitForceStop = nil
		}
		liveKitForceStopMu.Unlock()
	}
}

func activeLiveKitForceStop() func(time.Duration) error {
	liveKitForceStopMu.Lock()
	defer liveKitForceStopMu.Unlock()
	return liveKitForceStop
}
