package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/host"
	"github.com/zfsn114514/ZF-voice/server/internal/hostruntime"
	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
	"github.com/zfsn114514/ZF-voice/server/internal/mgmtapi"
	"github.com/zfsn114514/ZF-voice/server/internal/servicecontrol"
)

var version = "dev"

func main() {
	if len(os.Args) >= 2 && os.Args[1] == "service" {
		if len(os.Args) != 3 {
			slog.Error("用法：zfvoice-server service <install|uninstall|start|stop|restart|status>")
			os.Exit(2)
		}
		if err := servicecontrol.Manage(os.Args[2], ""); err != nil {
			slog.Error("Windows 服务操作失败", "error", err)
			os.Exit(1)
		}
		return
	}

	if len(os.Args) >= 2 && os.Args[1] == "status" {
		os.Exit(runStatus(os.Args[2:]))
	}

	listenFlag := flag.String("listen", "", "本机只读健康检查 HTTP 监听地址")
	pipeFlag := flag.String("pipe", "", "受保护的本机管理 IPC 管道名")
	flag.Parse()

	cfg, err := config.Load()
	if err != nil {
		slog.Error("配置无效", "error", err)
		os.Exit(2)
	}
	if *listenFlag != "" {
		if err := config.ValidateListenAddr(*listenFlag); err != nil {
			slog.Error("监听地址无效", "error", err)
			os.Exit(2)
		}
		cfg.ListenAddr = *listenFlag
	}
	if *pipeFlag != "" {
		if err := config.ValidatePipeName(*pipeFlag); err != nil {
			slog.Error("IPC 管道名无效", "error", err)
			os.Exit(2)
		}
		cfg.PipeName = *pipeFlag
	}

	run := func(ctx context.Context) error {
		if servicecontrol.IsWindowsService() {
			err := hostruntime.Run(ctx, cfg, version)
			if err != nil {
				_ = servicecontrol.WriteEvent(servicecontrol.EventError, servicecontrol.EventServiceFailed,
					servicecontrol.EventField{Key: "service", Value: "ZFVoiceHost"},
					servicecontrol.EventField{Key: "stage", Value: "runtime"},
					servicecontrol.SafeReasonField(err),
				)
			}
			return err
		}
		return host.Run(ctx, cfg, version)
	}

	if servicecontrol.IsWindowsService() {
		if err := servicecontrol.Run("ZFVoiceHost", run); err != nil {
			slog.Error("Windows 服务运行失败", "error", err)
			os.Exit(1)
		}
		return
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	slog.Info("ZFVoice 主机服务启动", "version", version, "health_http", cfg.ListenAddr, "ipc_pipe", cfg.PipeName)
	if err := run(ctx); err != nil {
		slog.Error("ZFVoice 主机服务退出异常", "error", err)
		os.Exit(1)
	}
}

// runStatus queries read-only management state through the authenticated local
// IPC channel. It requires elevation on Windows (or LocalSystem).
func runStatus(args []string) int {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	pipeName := fs.String("pipe", "", "目标 IPC 管道名")
	livekitOnly := fs.Bool("livekit", false, "仅输出 LiveKit 进程与健康状态")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	endpoint := *pipeName
	if endpoint == "" {
		cfg, err := config.Load()
		if err != nil {
			fmt.Fprintf(os.Stderr, "配置无效：%v\n", err)
			return 2
		}
		endpoint = cfg.PipeName
	} else if err := config.ValidatePipeName(endpoint); err != nil {
		fmt.Fprintf(os.Stderr, "IPC 管道名无效：%v\n", err)
		return 2
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cli, err := ipc.DialClient(ctx, endpoint, "zfvoice-cli-status")
	if err != nil {
		var ipcErr *ipc.Error
		if errors.As(err, &ipcErr) {
			fmt.Fprintf(os.Stderr, "管理 IPC 拒绝访问（%s）：请使用管理员权限运行本命令。\n", ipcErr.Code)
		} else {
			fmt.Fprintf(os.Stderr, "连接管理 IPC 失败：%v\n", err)
		}
		return 1
	}
	defer cli.Close()

	writeJSON := func(v any) int {
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		if err := enc.Encode(v); err != nil {
			fmt.Fprintf(os.Stderr, "输出状态失败：%v\n", err)
			return 1
		}
		return 0
	}

	if *livekitOnly {
		lk, err := mgmtapi.GetLiveKitStatus(ctx, cli)
		if err != nil {
			fmt.Fprintf(os.Stderr, "调用 livekit.status 失败：%v\n", err)
			return 1
		}
		return writeJSON(lk)
	}

	var info map[string]any
	if err := cli.Call(ctx, "host.info", map[string]any{}, &info); err != nil {
		fmt.Fprintf(os.Stderr, "调用 host.info 失败：%v\n", err)
		return 1
	}
	snap, err := mgmtapi.GetHostStatus(ctx, cli)
	if err != nil {
		var ipcErr *ipc.Error
		if errors.As(err, &ipcErr) && ipcErr.Code == ipc.ErrUnknownAction {
			info["status_error"] = "connected server does not support host.status"
		} else {
			fmt.Fprintf(os.Stderr, "调用 host.status 失败：%v\n", err)
			return 1
		}
	} else {
		info["status"] = snap
	}
	return writeJSON(info)
}
