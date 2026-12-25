//go:build windows

package servicecontrol

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

const serviceName = "ZFVoiceHost"

// stopWaitHintMillis is the maximum time SCM should wait for an orderly stop
// before it considers the service unresponsive. It must cover the bounded
// shutdown budget of hostruntime (management API, then LiveKit termination).
const stopWaitHintMillis = 45_000

var ErrWindowsOnly = errors.New("Windows service management is available only on Windows")

func IsWindowsService() bool {
	isService, err := svc.IsWindowsService()
	return err == nil && isService
}

type serviceHandler struct {
	run func(context.Context) error
}

func (h *serviceHandler) Execute(_ []string, requests <-chan svc.ChangeRequest, changes chan<- svc.Status) (bool, uint32) {
	changes <- svc.Status{State: svc.StartPending, WaitHint: stopWaitHintMillis}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	done := make(chan error, 1)
	go func() { done <- h.run(ctx) }()

	running := svc.Status{
		State:   svc.Running,
		Accepts: svc.AcceptStop | svc.AcceptShutdown,
	}
	changes <- running
	_ = WriteEvent(EventInfo, EventServiceStarted,
		EventField{Key: "service", Value: serviceName},
		EventField{Key: "stage", Value: "running"},
	)

	for {
		select {
		case request := <-requests:
			switch request.Cmd {
			case svc.Interrogate:
				changes <- running
			case svc.Stop, svc.Shutdown:
				changes <- svc.Status{State: svc.StopPending, WaitHint: stopWaitHintMillis}
				cancel()
				err := <-done
				if err != nil {
					_ = WriteEvent(EventError, EventServiceFailed,
						EventField{Key: "service", Value: serviceName},
						EventField{Key: "stage", Value: "stop"},
						SafeReasonField(err),
					)
					return true, 1
				}
				_ = WriteEvent(EventInfo, EventServiceStopped,
					EventField{Key: "service", Value: serviceName},
					EventField{Key: "stage", Value: "stopped"},
				)
				return true, 0
			}
		case err := <-done:
			if err != nil {
				_ = WriteEvent(EventError, EventServiceFailed,
					EventField{Key: "service", Value: serviceName},
					EventField{Key: "stage", Value: "run"},
					SafeReasonField(err),
				)
				return true, 1
			}
			_ = WriteEvent(EventInfo, EventServiceStopped,
				EventField{Key: "service", Value: serviceName},
				EventField{Key: "stage", Value: "exited"},
			)
			return true, 0
		}
	}
}

func Run(name string, run func(context.Context) error) error {
	if name == "" {
		name = serviceName
	}
	err := svc.Run(name, &serviceHandler{run: run})
	if err != nil {
		_ = WriteEvent(EventError, EventServiceFailed,
			EventField{Key: "service", Value: serviceName},
			EventField{Key: "stage", Value: "svc-run"},
			SafeReasonField(err),
		)
	}
	return err
}

func Manage(action string, _ string) error {
	manager, err := mgr.Connect()
	if err != nil {
		return fmt.Errorf("连接 Windows 服务管理器失败：%w", err)
	}
	defer manager.Disconnect()

	switch action {
	case "install":
		executable, err := os.Executable()
		if err != nil {
			return fmt.Errorf("获取程序路径失败：%w", err)
		}
		executable, err = filepath.Abs(executable)
		if err != nil {
			return fmt.Errorf("解析程序路径失败：%w", err)
		}
		service, err := manager.CreateService(serviceName, executable, mgr.Config{
			DisplayName:      "ZFVoice 主机服务",
			ServiceStartName: "LocalSystem",
			Description:      "ZFVoice 自托管服务器控制与管理服务",
			StartType:        mgr.StartAutomatic,
		})
		if err != nil {
			return fmt.Errorf("安装 Windows 服务失败：%w", err)
		}
		policy, err := LoadRecoveryPolicyFromEnv()
		if err != nil {
			_ = service.Delete()
			_ = service.Close()
			return fmt.Errorf("读取 Windows 服务恢复策略失败：%w", err)
		}
		plan, err := policy.Plan()
		if err != nil {
			_ = service.Delete()
			_ = service.Close()
			return fmt.Errorf("生成 Windows 服务恢复策略失败：%w", err)
		}
		recovery := make([]mgr.RecoveryAction, 0, len(plan.Actions))
		for _, action := range plan.Actions {
			switch action.Type {
			case ActionRestart:
				recovery = append(recovery, mgr.RecoveryAction{Type: mgr.ServiceRestart, Delay: action.Delay})
			default:
				recovery = append(recovery, mgr.RecoveryAction{Type: mgr.NoAction})
			}
		}
		if err := service.SetRecoveryActions(recovery, uint32(plan.ResetPeriod/time.Second)); err != nil {
			_ = service.Delete()
			_ = service.Close()
			return fmt.Errorf("配置 Windows 服务恢复策略失败：%w", err)
		}
		if err := service.SetRecoveryActionsOnNonCrashFailures(true); err != nil {
			_ = service.Delete()
			_ = service.Close()
			return fmt.Errorf("配置非崩溃退出恢复策略失败：%w", err)
		}
		if err := service.Close(); err != nil {
			return err
		}
		// Best-effort event source registration: a missing event source only
		// degrades diagnostics, it must not roll back a valid service install.
		if sourceErr := InstallEventSource(); sourceErr != nil {
			slog.Warn("注册 Windows 事件日志来源失败，服务仍已安装", "error", ErrorCategory(sourceErr))
		} else {
			fields := append([]EventField{
				{Key: "service", Value: serviceName},
				{Key: "stage", Value: "install"},
			}, plan.Summary()...)
			_ = WriteEvent(EventInfo, EventRecoveryConfigured, fields...)
		}
		return nil
	case "uninstall":
		service, err := manager.OpenService(serviceName)
		if err != nil {
			return fmt.Errorf("打开 Windows 服务失败：%w", err)
		}
		defer service.Close()
		if status, queryErr := service.Query(); queryErr == nil && status.State != svc.Stopped {
			_, _ = service.Control(svc.Stop)
			if err := waitForState(service, svc.Stopped); err != nil {
				return err
			}
		}
		if err := service.Delete(); err != nil {
			return fmt.Errorf("卸载 Windows 服务失败：%w", err)
		}
		if err := RemoveEventSource(); err != nil {
			slog.Warn("移除 Windows 事件日志来源失败", "error", ErrorCategory(err))
		}
		return nil
	case "start", "stop", "restart", "status":
		service, err := manager.OpenService(serviceName)
		if err != nil {
			return fmt.Errorf("打开 Windows 服务失败（可能尚未安装）：%w", err)
		}
		defer service.Close()
		return controlService(service, action)
	default:
		return fmt.Errorf("未知服务操作 %q；可用操作：install、uninstall、start、stop、restart、status", action)
	}
}

func controlService(service *mgr.Service, action string) error {
	status, err := service.Query()
	if err != nil {
		return fmt.Errorf("查询 Windows 服务状态失败：%w", err)
	}

	switch action {
	case "status":
		fmt.Printf("ZFVoice 服务状态：%v\n", status.State)
		return nil
	case "start":
		if status.State == svc.Running {
			return nil
		}
		if err := service.Start(); err != nil {
			return fmt.Errorf("启动 Windows 服务失败：%w", err)
		}
		return waitForState(service, svc.Running)
	case "stop":
		if status.State == svc.Stopped {
			return nil
		}
		if _, err := service.Control(svc.Stop); err != nil {
			return fmt.Errorf("停止 Windows 服务失败：%w", err)
		}
		return waitForState(service, svc.Stopped)
	case "restart":
		if status.State != svc.Stopped {
			if _, err := service.Control(svc.Stop); err != nil {
				return fmt.Errorf("重启前停止服务失败：%w", err)
			}
			if err := waitForState(service, svc.Stopped); err != nil {
				return err
			}
		}
		if err := service.Start(); err != nil {
			return fmt.Errorf("重新启动 Windows 服务失败：%w", err)
		}
		return waitForState(service, svc.Running)
	default:
		return fmt.Errorf("未知服务操作：%s", action)
	}
}

func waitForState(service *mgr.Service, target svc.State) error {
	deadline := time.Now().Add(30 * time.Second)
	for time.Now().Before(deadline) {
		status, err := service.Query()
		if err == nil && status.State == target {
			return nil
		}
		time.Sleep(300 * time.Millisecond)
	}
	return fmt.Errorf("等待 Windows 服务进入状态 %v 超时", target)
}
