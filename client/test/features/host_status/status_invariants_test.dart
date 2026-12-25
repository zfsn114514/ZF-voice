import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/host_status/host_status.dart';

StatusSnapshot makeSnapshot({
  int schemaVersion = 1,
  bool managementOk = true,
  ManagementState managementState = ManagementState.running,
  bool managed = true,
  ProcessState processState = ProcessState.running,
  bool processRunning = true,
  int pid = 1234,
  HealthState healthState = HealthState.healthy,
  bool healthReady = true,
  int consecutiveFailures = 0,
  RegistrationState registrationState = RegistrationState.unconfigured,
  bool registered = false,
  String? serverId,
  String? registrationReason,
  ReachabilityState reachabilityState = ReachabilityState.unverified,
  bool reachable = false,
}) {
  return StatusSnapshot(
    schemaVersion: schemaVersion,
    timestamp: '2026-12-25T08:00:00Z',
    management: ManagementStatus(
      ok: managementOk,
      state: managementState,
      version: '0.1.0',
      serviceMode: 'windows-service',
      protocolVersion: 1,
      uptimeSeconds: 10,
    ),
    livekit: LiveKitStatus(
      managed: managed,
      process: LiveKitProcessStatus(
        state: processState,
        running: processRunning,
        pid: pid,
        restartCount: 0,
        maxRestarts: 5,
      ),
      health: LiveKitHealthStatus(
        state: healthState,
        ready: healthReady,
        consecutiveFailures: consecutiveFailures,
      ),
    ),
    registration: RegistrationStatus(
      state: registrationState,
      registered: registered,
      serverId: serverId,
      reason: registrationReason,
    ),
    publicReachability: PublicReachabilityStatus(
      state: reachabilityState,
      reachable: reachable,
    ),
  );
}

void main() {
  group('StatusInvariants.validate', () {
    test('accepts a consistent five-dimension snapshot', () {
      expect(StatusInvariants.validate(makeSnapshot()), isEmpty);
    });

    test('rejects process not running while health is ready', () {
      final List<String> violations = StatusInvariants.validate(
        makeSnapshot(
          processState: ProcessState.restarting,
          processRunning: false,
          pid: 99,
          healthReady: true,
        ),
      );
      expect(violations, isNotEmpty);
      expect(
        violations.join('\n'),
        contains('health cannot be ready when LiveKit process is not running'),
      );
      expect(violations.join('\n'), contains('pid 0'));
    });

    test('rejects ready health with non-healthy state', () {
      final List<String> violations = StatusInvariants.validate(
        makeSnapshot(healthState: HealthState.unhealthy, healthReady: true),
      );
      expect(violations.join('\n'), contains('ready health must have state healthy'));
    });

    test('rejects unmanaged LiveKit claiming process or health activity', () {
      final List<String> violations = StatusInvariants.validate(
        makeSnapshot(managed: false, processRunning: true, healthReady: true),
      );
      expect(violations.join('\n'),
          contains('unmanaged LiveKit must report stopped process and unknown health'));
    });

    test('rejects unconfigured registration claiming registered', () {
      final List<String> violations = StatusInvariants.validate(
        makeSnapshot(
          registrationState: RegistrationState.unconfigured,
          registered: true,
          serverId: 'srv_fake',
        ),
      );
      expect(violations.join('\n'), contains('registered=true requires state registered'));
      expect(violations.join('\n'),
          contains('unconfigured registration cannot claim registered'));
    });

    test('rejects non-registered state with server_id', () {
      final List<String> violations = StatusInvariants.validate(
        makeSnapshot(
          registrationState: RegistrationState.failed,
          serverId: 'srv_stale',
        ),
      );
      expect(violations.join('\n'),
          contains('non-registered state must not claim registration or server_id'));
    });

    test('rejects unverified public reachability claiming reachable', () {
      final List<String> violations = StatusInvariants.validate(
        makeSnapshot(
          reachabilityState: ReachabilityState.unverified,
          reachable: true,
        ),
      );
      expect(violations.join('\n'),
          contains('reachable=true requires state reachable'));
    });

    test('rejects unsupported schema version and non-running management', () {
      final List<String> violations = StatusInvariants.validate(
        makeSnapshot(schemaVersion: 2, managementOk: false),
      );
      expect(violations.join('\n'), contains('schema_version must be 1'));
      expect(violations.join('\n'), contains('management must be ok and running'));
    });

    test('accepts registered and reachable only when states agree', () {
      expect(
        StatusInvariants.validate(
          makeSnapshot(
            registrationState: RegistrationState.registered,
            registered: true,
            serverId: 'srv_001',
            reachabilityState: ReachabilityState.reachable,
            reachable: true,
          ),
        ),
        isEmpty,
      );
    });
  });

  group('StatusInvariants.normalize', () {
    test('never infers registration or public reachability from local health', () {
      final StatusSnapshot normalized = StatusInvariants.normalize(
        makeSnapshot(
          schemaVersion: 0,
          registrationState: RegistrationState.unknown,
          reachabilityState: ReachabilityState.unknown,
        ),
      );
      expect(normalized.schemaVersion, 1);
      expect(normalized.registration.state, RegistrationState.unconfigured);
      expect(normalized.registration.registered, isFalse);
      expect(normalized.publicReachability.state, ReachabilityState.unverified);
      expect(normalized.publicReachability.reachable, isFalse);
      expect(StatusInvariants.validate(normalized), isEmpty);
    });

    test('forces health not ready and pid 0 when process stops', () {
      final StatusSnapshot normalized = StatusInvariants.normalize(
        makeSnapshot(processRunning: false, pid: 1234, healthReady: true),
      );
      expect(normalized.livekit.process.pid, 0);
      expect(normalized.livekit.health.ready, isFalse);
      expect(StatusInvariants.validate(normalized), isEmpty);
    });

    test('clears contradictory registration and reachability claims', () {
      final StatusSnapshot normalized = StatusInvariants.normalize(
        makeSnapshot(
          registrationState: RegistrationState.failed,
          registered: true,
          serverId: 'srv_stale',
          reachabilityState: ReachabilityState.unreachable,
          reachable: true,
        ),
      );
      expect(normalized.registration.state, RegistrationState.registered);
      expect(normalized.registration.registered, isTrue);
      expect(normalized.publicReachability.state, ReachabilityState.reachable);
      expect(normalized.publicReachability.reachable, isTrue);
      expect(StatusInvariants.validate(normalized), isEmpty);
    });

    test('normalizes unmanaged LiveKit to stopped/unknown', () {
      final StatusSnapshot normalized = StatusInvariants.normalize(
        makeSnapshot(managed: false, processRunning: true, healthReady: true),
      );
      expect(normalized.livekit.process.state, ProcessState.stopped);
      expect(normalized.livekit.process.running, isFalse);
      expect(normalized.livekit.health.state, HealthState.unknown);
      expect(normalized.livekit.health.ready, isFalse);
      expect(StatusInvariants.validate(normalized), isEmpty);
    });
  });
}
