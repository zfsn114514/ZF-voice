import 'package:zfvoice_client/core/config.dart';

import 'package:zfvoice_client/features/host_status/status_enums.dart';
import 'package:zfvoice_client/features/host_status/status_models.dart';

/// 五维状态一致性不变量，镜像 server/internal/hoststatus/aggregator.go。
///
/// 五个维度绝不互相冒充：管理 API 存活 != LiveKit 进程运行 != 健康就绪
/// != 控制平面已注册 != 公网可达。
abstract final class StatusInvariants {
  /// 返回违反的不变量描述；空列表表示快照一致。
  static List<String> validate(StatusSnapshot snapshot) {
    final List<String> violations = <String>[];

    if (snapshot.schemaVersion != AppConfig.statusSchemaVersion) {
      violations.add(
        'schema_version must be ${AppConfig.statusSchemaVersion}, got ${snapshot.schemaVersion}',
      );
    }
    if (!snapshot.management.ok ||
        snapshot.management.state != ManagementState.running) {
      violations.add('management must be ok and running over authenticated IPC');
    }

    final LiveKitStatus lk = snapshot.livekit;
    if (!lk.managed) {
      if (lk.process.state != ProcessState.stopped ||
          lk.process.running ||
          lk.process.pid != 0 ||
          lk.health.state != HealthState.unknown ||
          lk.health.ready ||
          lk.health.consecutiveFailures != 0) {
        violations.add(
          'unmanaged LiveKit must report stopped process and unknown health',
        );
      }
    }
    if (!lk.process.running && lk.process.pid != 0) {
      violations.add('non-running LiveKit process must have pid 0');
    }
    if (!lk.process.running && lk.health.ready) {
      violations.add('health cannot be ready when LiveKit process is not running');
    }
    if (lk.health.ready && lk.health.state != HealthState.healthy) {
      violations.add('ready health must have state healthy');
    }

    final RegistrationStatus registration = snapshot.registration;
    if (registration.registered &&
        registration.state != RegistrationState.registered) {
      violations.add('registered=true requires state registered');
    }
    if (registration.state != RegistrationState.registered &&
        (registration.registered ||
            (registration.serverId != null && registration.serverId!.isNotEmpty))) {
      violations.add('non-registered state must not claim registration or server_id');
    }
    if (registration.state == RegistrationState.unconfigured &&
        registration.registered) {
      violations.add('unconfigured registration cannot claim registered');
    }

    final PublicReachabilityStatus publicReachability =
        snapshot.publicReachability;
    if (publicReachability.reachable &&
        publicReachability.state != ReachabilityState.reachable) {
      violations.add('reachable=true requires state reachable');
    }
    if (publicReachability.state != ReachabilityState.reachable &&
        publicReachability.reachable) {
      violations.add('non-reachable state must not claim reachable');
    }

    return violations;
  }

  /// 与 Go: NormalizeSnapshot 一致，返回强制满足不变量后的副本。
  ///
  /// 规范化只修正矛盾的组合，绝不从本地健康推断控制平面注册或公网可达：
  /// 默认值分别是 unconfigured 与 unverified。
  static StatusSnapshot normalize(StatusSnapshot snapshot) {
    final int schemaVersion = snapshot.schemaVersion == 0
        ? AppConfig.statusSchemaVersion
        : snapshot.schemaVersion;
    final String timestamp = snapshot.timestamp.isEmpty
        ? DateTime.now().toUtc().toIso8601String()
        : snapshot.timestamp;
    final ManagementStatus management = ManagementStatus(
      ok: true,
      state: snapshot.management.state == ManagementState.unknown
          ? ManagementState.running
          : snapshot.management.state,
      version: snapshot.management.version,
      serviceMode: snapshot.management.serviceMode,
      protocolVersion: snapshot.management.protocolVersion,
      uptimeSeconds: snapshot.management.uptimeSeconds,
    );

    final LiveKitStatus livekit = _normalizeLiveKit(snapshot.livekit);
    final RegistrationStatus registration =
        _normalizeRegistration(snapshot.registration);
    final PublicReachabilityStatus publicReachability =
        _normalizePublicReachability(snapshot.publicReachability);

    return StatusSnapshot(
      schemaVersion: schemaVersion,
      timestamp: timestamp,
      management: management,
      livekit: livekit,
      registration: registration,
      publicReachability: publicReachability,
    );
  }

  static LiveKitStatus _normalizeLiveKit(LiveKitStatus lk) {
    if (!lk.managed) {
      return LiveKitStatus(
        managed: false,
        detail: lk.detail,
        process: LiveKitProcessStatus(
          state: ProcessState.stopped,
          running: false,
          pid: 0,
          restartCount: 0,
          maxRestarts: lk.process.maxRestarts,
          lastExitAt: lk.process.lastExitAt,
          lastError: lk.process.lastError,
        ),
        health: LiveKitHealthStatus(
          state: HealthState.unknown,
          ready: false,
          consecutiveFailures: 0,
          lastCheckedAt: lk.health.lastCheckedAt,
          lastError: lk.health.lastError,
        ),
      );
    }
    final bool running = lk.process.running;
    final bool ready = running && lk.health.ready;
    return LiveKitStatus(
      managed: true,
      detail: lk.detail,
      process: LiveKitProcessStatus(
        state: lk.process.state,
        running: running,
        pid: running ? lk.process.pid : 0,
        startedAt: lk.process.startedAt,
        restartCount: lk.process.restartCount,
        maxRestarts: lk.process.maxRestarts,
        lastExitAt: lk.process.lastExitAt,
        lastError: lk.process.lastError,
      ),
      health: LiveKitHealthStatus(
        state: ready ? HealthState.healthy : lk.health.state,
        ready: ready,
        lastCheckedAt: lk.health.lastCheckedAt,
        latencyMillis: lk.health.latencyMillis,
        consecutiveFailures: lk.health.consecutiveFailures,
        lastError: lk.health.lastError,
      ),
    );
  }

  static RegistrationStatus _normalizeRegistration(RegistrationStatus reg) {
    final RegistrationState state = reg.registered
        ? RegistrationState.registered
        : (reg.state == RegistrationState.unknown
            ? RegistrationState.unconfigured
            : reg.state);
    final bool registered = state == RegistrationState.registered;
    return RegistrationStatus(
      state: state,
      registered: registered,
      serverId: registered ? reg.serverId : null,
      reason: reg.reason,
    );
  }

  static PublicReachabilityStatus _normalizePublicReachability(
    PublicReachabilityStatus pr,
  ) {
    final ReachabilityState state = pr.reachable
        ? ReachabilityState.reachable
        : (pr.state == ReachabilityState.unknown
            ? ReachabilityState.unverified
            : pr.state);
    return PublicReachabilityStatus(
      state: state,
      reachable: state == ReachabilityState.reachable,
      checkedAt: pr.checkedAt,
      target: pr.target,
      reason: pr.reason,
    );
  }
}
