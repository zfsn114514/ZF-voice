import 'dart:convert';

import 'package:zfvoice_client/core/config.dart';

import 'package:zfvoice_client/features/host_status/status_enums.dart';

/// 逐字段镜像 server/internal/hoststatus/types.go 的 JSON 契约。
///
/// 字段名与 Go 结构体的 `json:"..."` tag 完全一致；`omitempty` 字段为 null
/// 或空值时在 [toJson] 中省略。所有字段均为非敏感状态，仅允许通过受保护
/// 本机管理 IPC 获取（见 ADR-0001 / ADR-0002）。

Map<String, Object?> _asMap(Object? raw, String field) {
  if (raw is Map<String, Object?>) {
    return raw;
  }
  throw FormatException('Expected JSON object for $field');
}

String _requireString(Map<String, Object?> json, String key) {
  final Object? value = json[key];
  if (value is String) {
    return value;
  }
  throw FormatException('Expected string for $key');
}

String? _optionalString(Map<String, Object?> json, String key) {
  final Object? value = json[key];
  if (value == null) {
    return null;
  }
  if (value is String) {
    return value;
  }
  throw FormatException('Expected string for $key');
}

bool _requireBool(Map<String, Object?> json, String key) {
  final Object? value = json[key];
  if (value is bool) {
    return value;
  }
  throw FormatException('Expected bool for $key');
}

int _requireInt(Map<String, Object?> json, String key) {
  final Object? value = json[key];
  if (value is int) {
    return value;
  }
  throw FormatException('Expected int for $key');
}

int? _optionalInt(Map<String, Object?> json, String key) {
  final Object? value = json[key];
  if (value == null) {
    return null;
  }
  if (value is int) {
    return value;
  }
  throw FormatException('Expected int for $key');
}

void _putOptionalString(
  Map<String, Object?> json,
  String key,
  String? value,
) {
  if (value != null && value.isNotEmpty) {
    json[key] = value;
  }
}

void _putOptionalInt(Map<String, Object?> json, String key, int? value) {
  if (value != null && value != 0) {
    json[key] = value;
  }
}

/// Go: ManagementStatus（管理 API 存活，仅此一维）。
class ManagementStatus {
  const ManagementStatus({
    required this.ok,
    required this.state,
    required this.version,
    required this.serviceMode,
    required this.protocolVersion,
    required this.uptimeSeconds,
  });

  factory ManagementStatus.fromJson(Object? raw) {
    final Map<String, Object?> json = _asMap(raw, 'management');
    return ManagementStatus(
      ok: _requireBool(json, 'ok'),
      state: ManagementState.fromJson(_requireString(json, 'state')),
      version: _requireString(json, 'version'),
      serviceMode: _requireString(json, 'service_mode'),
      protocolVersion: _requireInt(json, 'protocol_version'),
      uptimeSeconds: _requireInt(json, 'uptime_seconds'),
    );
  }

  final bool ok;
  final ManagementState state;
  final String version;
  final String serviceMode;
  final int protocolVersion;
  final int uptimeSeconds;

  Map<String, Object?> toJson() => <String, Object?>{
        'ok': ok,
        'state': state.value,
        'version': version,
        'service_mode': serviceMode,
        'protocol_version': protocolVersion,
        'uptime_seconds': uptimeSeconds,
      };
}

/// Go: LiveKitProcessStatus（子进程生命周期，与就绪状态分离）。
class LiveKitProcessStatus {
  const LiveKitProcessStatus({
    required this.state,
    required this.running,
    required this.pid,
    required this.restartCount,
    required this.maxRestarts,
    this.startedAt,
    this.lastExitAt,
    this.lastError,
  });

  factory LiveKitProcessStatus.fromJson(Object? raw) {
    final Map<String, Object?> json = _asMap(raw, 'process');
    return LiveKitProcessStatus(
      state: ProcessState.fromJson(_requireString(json, 'state')),
      running: _requireBool(json, 'running'),
      pid: _requireInt(json, 'pid'),
      startedAt: _optionalString(json, 'started_at'),
      restartCount: _requireInt(json, 'restart_count'),
      maxRestarts: _requireInt(json, 'max_restarts'),
      lastExitAt: _optionalString(json, 'last_exit_at'),
      lastError: _optionalString(json, 'last_error'),
    );
  }

  final ProcessState state;
  final bool running;
  final int pid;
  final String? startedAt;
  final int restartCount;
  final int maxRestarts;
  final String? lastExitAt;
  final String? lastError;

  Map<String, Object?> toJson() {
    final Map<String, Object?> json = <String, Object?>{
      'state': state.value,
      'running': running,
      'pid': pid,
      'restart_count': restartCount,
      'max_restarts': maxRestarts,
    };
    _putOptionalString(json, 'started_at', startedAt);
    _putOptionalString(json, 'last_exit_at', lastExitAt);
    _putOptionalString(json, 'last_error', lastError);
    return json;
  }
}

/// Go: LiveKitHealthStatus（最近一次健康探测结果）。
class LiveKitHealthStatus {
  const LiveKitHealthStatus({
    required this.state,
    required this.ready,
    required this.consecutiveFailures,
    this.lastCheckedAt,
    this.latencyMillis,
    this.lastError,
  });

  factory LiveKitHealthStatus.fromJson(Object? raw) {
    final Map<String, Object?> json = _asMap(raw, 'health');
    return LiveKitHealthStatus(
      state: HealthState.fromJson(_requireString(json, 'state')),
      ready: _requireBool(json, 'ready'),
      lastCheckedAt: _optionalString(json, 'last_checked_at'),
      latencyMillis: _optionalInt(json, 'latency_ms'),
      consecutiveFailures: _requireInt(json, 'consecutive_failures'),
      lastError: _optionalString(json, 'last_error'),
    );
  }

  final HealthState state;
  final bool ready;
  final String? lastCheckedAt;
  final int? latencyMillis;
  final int consecutiveFailures;
  final String? lastError;

  Map<String, Object?> toJson() {
    final Map<String, Object?> json = <String, Object?>{
      'state': state.value,
      'ready': ready,
      'consecutive_failures': consecutiveFailures,
    };
    _putOptionalString(json, 'last_checked_at', lastCheckedAt);
    _putOptionalInt(json, 'latency_ms', latencyMillis);
    _putOptionalString(json, 'last_error', lastError);
    return json;
  }
}

/// Go: LiveKitStatus（managed + process + health 子树）。
class LiveKitStatus {
  const LiveKitStatus({
    required this.managed,
    required this.process,
    required this.health,
    this.detail,
  });

  /// 与 Go: UnmanagedLiveKitStatus 的默认语义一致。
  factory LiveKitStatus.unmanaged([
    String detail = 'LiveKit supervision is not active in this process',
  ]) {
    return LiveKitStatus(
      managed: false,
      detail: detail,
      process: const LiveKitProcessStatus(
        state: ProcessState.stopped,
        running: false,
        pid: 0,
        restartCount: 0,
        maxRestarts: 0,
      ),
      health: const LiveKitHealthStatus(
        state: HealthState.unknown,
        ready: false,
        consecutiveFailures: 0,
      ),
    );
  }

  factory LiveKitStatus.fromJson(Object? raw) {
    final Map<String, Object?> json = _asMap(raw, 'livekit');
    return LiveKitStatus(
      managed: _requireBool(json, 'managed'),
      detail: _optionalString(json, 'detail'),
      process: LiveKitProcessStatus.fromJson(json['process']),
      health: LiveKitHealthStatus.fromJson(json['health']),
    );
  }

  final bool managed;
  final String? detail;
  final LiveKitProcessStatus process;
  final LiveKitHealthStatus health;

  Map<String, Object?> toJson() {
    final Map<String, Object?> json = <String, Object?>{
      'managed': managed,
      'process': process.toJson(),
      'health': health.toJson(),
    };
    _putOptionalString(json, 'detail', detail);
    return json;
  }
}

/// Go: RegistrationStatus（控制平面注册状态）。
///
/// 在 B-03 / C-01 完成前如实报告 [RegistrationState.unconfigured]，
/// 绝不伪造已注册或 server_id。
class RegistrationStatus {
  const RegistrationStatus({
    required this.state,
    required this.registered,
    this.serverId,
    this.reason,
  });

  /// 与 Go: UnconfiguredRegistrationStatus 一致。
  factory RegistrationStatus.unconfigured() {
    return const RegistrationStatus(
      state: RegistrationState.unconfigured,
      registered: false,
      reason: 'server registration on the control plane is not configured on this host',
    );
  }

  factory RegistrationStatus.fromJson(Object? raw) {
    final Map<String, Object?> json = _asMap(raw, 'registration');
    return RegistrationStatus(
      state: RegistrationState.fromJson(_requireString(json, 'state')),
      registered: _requireBool(json, 'registered'),
      serverId: _optionalString(json, 'server_id'),
      reason: _optionalString(json, 'reason'),
    );
  }

  final RegistrationState state;
  final bool registered;
  final String? serverId;
  final String? reason;

  Map<String, Object?> toJson() {
    final Map<String, Object?> json = <String, Object?>{
      'state': state.value,
      'registered': registered,
    };
    _putOptionalString(json, 'server_id', serverId);
    _putOptionalString(json, 'reason', reason);
    return json;
  }
}

/// Go: PublicReachabilityStatus（公网入口可达性）。
///
/// 默认 [ReachabilityState.unverified]；本地回环健康或 LiveKit 就绪
/// 都不能推断公网可达，更不能证明 UDP 媒体可达（当前无 TURN）。
class PublicReachabilityStatus {
  const PublicReachabilityStatus({
    required this.state,
    required this.reachable,
    this.checkedAt,
    this.target,
    this.reason,
  });

  /// 与 Go: UnverifiedPublicReachabilityStatus 一致。
  factory PublicReachabilityStatus.unverified([
    String reason = 'no public endpoint check has been performed',
  ]) {
    return PublicReachabilityStatus(
      state: ReachabilityState.unverified,
      reachable: false,
      reason: reason.isEmpty
          ? 'no public endpoint check has been performed'
          : reason,
    );
  }

  factory PublicReachabilityStatus.fromJson(Object? raw) {
    final Map<String, Object?> json = _asMap(raw, 'public_reachability');
    return PublicReachabilityStatus(
      state: ReachabilityState.fromJson(_requireString(json, 'state')),
      reachable: _requireBool(json, 'reachable'),
      checkedAt: _optionalString(json, 'checked_at'),
      target: _optionalString(json, 'target'),
      reason: _optionalString(json, 'reason'),
    );
  }

  final ReachabilityState state;
  final bool reachable;
  final String? checkedAt;
  final String? target;
  final String? reason;

  Map<String, Object?> toJson() {
    final Map<String, Object?> json = <String, Object?>{
      'state': state.value,
      'reachable': reachable,
    };
    _putOptionalString(json, 'checked_at', checkedAt);
    _putOptionalString(json, 'target', target);
    _putOptionalString(json, 'reason', reason);
    return json;
  }
}

/// Go: StatusSnapshot（host.status 的五维完整快照）。
class StatusSnapshot {
  const StatusSnapshot({
    required this.schemaVersion,
    required this.timestamp,
    required this.management,
    required this.livekit,
    required this.registration,
    required this.publicReachability,
  });

  /// 解析 Go JSON 文本；字段缺失或类型不符时抛出 [FormatException]。
  factory StatusSnapshot.fromJsonText(String text) {
    return StatusSnapshot.fromJson(jsonDecode(text));
  }

  factory StatusSnapshot.fromJson(Object? raw) {
    final Map<String, Object?> json = _asMap(raw, 'StatusSnapshot');
    return StatusSnapshot(
      schemaVersion: _requireInt(json, 'schema_version'),
      timestamp: _requireString(json, 'timestamp'),
      management: ManagementStatus.fromJson(json['management']),
      livekit: LiveKitStatus.fromJson(json['livekit']),
      registration: RegistrationStatus.fromJson(json['registration']),
      publicReachability:
          PublicReachabilityStatus.fromJson(json['public_reachability']),
    );
  }

  final int schemaVersion;
  final String timestamp;
  final ManagementStatus management;
  final LiveKitStatus livekit;
  final RegistrationStatus registration;
  final PublicReachabilityStatus publicReachability;

  Map<String, Object?> toJson() => <String, Object?>{
        'schema_version': schemaVersion,
        'timestamp': timestamp,
        'management': management.toJson(),
        'livekit': livekit.toJson(),
        'registration': registration.toJson(),
        'public_reachability': publicReachability.toJson(),
      };

  String toJsonText() => jsonEncode(toJson());

  /// 与 AppConfig.statusSchemaVersion 一致。
  bool get hasSupportedSchemaVersion =>
      schemaVersion == AppConfig.statusSchemaVersion;
}
