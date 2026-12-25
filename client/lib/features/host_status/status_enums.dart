/// 五维状态枚举，逐项镜像 server/internal/hoststatus/types.go 中的状态常量。
///
/// 未识别的未来状态统一映射到 [unknown]，避免解析失败导致管理界面崩溃；
/// 枚举的 [value] 与 Go 侧 JSON 字符串一一对应。
library;

enum ManagementState {
  running('running'),
  unknown('unknown');

  const ManagementState(this.value);

  final String value;

  static ManagementState fromJson(String raw) {
    for (final ManagementState state in ManagementState.values) {
      if (state.value == raw) {
        return state;
      }
    }
    return ManagementState.unknown;
  }
}

enum ProcessState {
  stopped('stopped'),
  starting('starting'),
  running('running'),
  restarting('restarting'),
  failed('failed'),
  unknown('unknown');

  const ProcessState(this.value);

  final String value;

  static ProcessState fromJson(String raw) {
    for (final ProcessState state in ProcessState.values) {
      if (state.value == raw) {
        return state;
      }
    }
    return ProcessState.unknown;
  }
}

enum HealthState {
  unknown('unknown'),
  checking('checking'),
  healthy('healthy'),
  unhealthy('unhealthy'),
  timeout('timeout');

  const HealthState(this.value);

  final String value;

  static HealthState fromJson(String raw) {
    for (final HealthState state in HealthState.values) {
      if (state.value == raw) {
        return state;
      }
    }
    return HealthState.unknown;
  }
}

enum RegistrationState {
  unconfigured('unconfigured'),
  registering('registering'),
  registered('registered'),
  failed('failed'),
  unknown('unknown');

  const RegistrationState(this.value);

  final String value;

  static RegistrationState fromJson(String raw) {
    for (final RegistrationState state in RegistrationState.values) {
      if (state.value == raw) {
        return state;
      }
    }
    return RegistrationState.unknown;
  }
}

enum ReachabilityState {
  unverified('unverified'),
  checking('checking'),
  reachable('reachable'),
  unreachable('unreachable'),
  unknown('unknown');

  const ReachabilityState(this.value);

  final String value;

  static ReachabilityState fromJson(String raw) {
    for (final ReachabilityState state in ReachabilityState.values) {
      if (state.value == raw) {
        return state;
      }
    }
    return ReachabilityState.unknown;
  }
}
