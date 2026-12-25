package main

import (
	"context"
	"flag"
	"log/slog"
	"os"
	"os/signal"
	"syscall"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/host"
	"github.com/zfsn114514/ZF-voice/server/internal/hostruntime"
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

	listenFlag := flag.String("listen", "", "本机管理 API 监听地址")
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

	run := func(ctx context.Context) error {
		if servicecontrol.IsWindowsService() {
			return hostruntime.Run(ctx, cfg, version)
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

	slog.Info("ZFVoice 主机服务启动", "version", version, "listen", cfg.ListenAddr)
	if err := run(ctx); err != nil {
		slog.Error("ZFVoice 主机服务退出异常", "error", err)
		os.Exit(1)
	}
}
